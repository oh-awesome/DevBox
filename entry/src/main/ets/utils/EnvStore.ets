/**
 * EnvStore —— 统一环境数据层（UI 与 MCP 共用；进程内单例，主/托盘进程各一份）
 *
 * 设计原则：
 * 1. 远程数据（manifest/发现服务）——纯 ArkTS http 异步任务解析，零 shell
 * 2. 本地已装——安装账本（DevEnvRegistry）为源；shell 仅做纠正
 *    （active 链接读取 + 目录存在性 + 账本外目录补充），纠正走简单批量命令异步执行
 * 3. 二级包管理器清单（pip/npm/brew）——shell 获取（各一条简单命令，异步）
 * 4. 失效时机：首次访问 / 任务完成（runtime_epoch）/ 手动刷新 refreshAll()
 *
 * 消费方式：
 * - 同步快照：EnvStore.available(pkg) / EnvStore.installed(pkg)（缓存直读，切页零开销）
 * - 刷新入口：ensureRemote / ensureLocal / refreshEco / refreshAll（刷新完 bump envstore_epoch）
 */
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { resourceManager } from '@kit.LocalizationKit';
import { common } from '@kit.AbilityKit';
import { ArtifactsRepo, RepoVersion } from './ArtifactsRepo';
import { DiscoveryService, DiscoveryConfig } from './DiscoveryService';
import { DevEnvRegistry, PkgRecord } from './DevEnvRegistry';
import { BrewPathPrefs } from './McpPrefs';
import { DevEnvPaths } from './DevEnvPaths';
import { DevTask } from './DevTask';
import { BrewEnv } from './BrewEnv';
import { GunzipUtil } from './GunzipUtil';
import { PyCatalogService } from './PyCatalogService';
import { PyVersionsService } from './PyVersionsService';
import { NpmCatalogService } from './NpmCatalogService';
import { ConanCatalogService } from './ConanCatalogService';






import fs from '@ohos.file.fs';
import { execSync } from 'libdevbox_native.so';






const TAG = 'EnvStore';
const HOME: string = '/storage/Users/currentUser';
const MANIFEST_CACHE: string = 'manifest_cache.json';
/** 制品目录在公共配置区的副本（与安装账本同一个目录，不随应用卸载被清掉）：应用卸载重装、
 *  应用数据被清空之后，制品目录从它读回来——离线时卸载照样按配方执行 */
const PUBLIC_MANIFEST: string = `${HOME}/usr/local/.devbox/devbox-manifest.json`;

/** 本地已装快照（账本为源 + 纠正结果） */
export interface InstalledSnapshot {
  vers: string[];      // 已装版本（降序）
  active: string;      // current 链接指向（空=无）
  updatedAt: number;
}

/** 运行时包族（语言页/总览用） */
const RUNTIME_PKGS: string[] = ['python', 'BiShengJDK', 'rust', 'node', 'lua', 'perl', 'php', 'go'];

export class EnvStore {

  // ── 远程目录（manifest 全量，一次拉取按包切片） ──
  private static remoteVersions: Record<string, RepoVersion[]> = {};
  private static remoteSummaries: Record<string, string> = {};
  // 包级元数据（解析 manifest 各包的 homepage / license / maintainer / category）
  private static remoteHomepages: Record<string, string> = {};
  private static remoteLicenses: Record<string, string> = {};
  private static remoteMaintainers: Record<string, string> = {};
  private static remoteCategories: Record<string, string> = {};
  private static remoteAt: number = 0;
  private static remoteLoading: boolean = false;
  private static retried: boolean = false;

  // ── 种子目录（rawfile 构建期快照：离线/慢网首屏秒开，manifest 到达后补全版本） ──
  private static seedNames: string[] = [];
  private static seedSummaries: Record<string, string> = {};
  private static seedCategories: Record<string, string> = {};
  private static seedLoaded: boolean = false;

  // ── manifest 磁盘缓存（上次拉取的原文存应用数据，另在公共配置区存一份副本；
  // 启动先用旧数据渲染，后台拉新覆盖刷新） ──
  private static filesDir: string = '';
  private static diskCacheTried: boolean = false;
  /** 本地缓存 manifest 对应的 CDN 指纹（两步协议零流量判定用） */
  private static cachedSha256: string = '';

  // ── 本地已装（账本 + 纠正缓存） ──
  private static installedCache: Record<string, InstalledSnapshot> = {};
  private static localAt: number = 0;
  private static correcting: boolean = false;
  // 一次纠正在途时又来了纠正请求：把包名记下来，在途的跑完后按并集重扫（不能直接丢弃——
  // 在途那一轮的清单可能早于期间发生的卸载，回填时会被跳过，快照就一直停在失效态）
  private static correctQueue: string[] = [];

  // ── 二级包管理器清单 ──
  private static ecoPip: string[] = [];
  private static ecoNpm: string[] = [];
  private static ecoBrew: string[] = [];
  private static ecoAt: number = 0;

  /** 数据纪元：页面 @StorageProp('envstore_epoch') @Watch 响应刷新 */
  static bump(): void {
    AppStorage.setOrCreate('envstore_epoch', Date.now());
    // 数据更新同时通知 runtime_epoch：语言页监听的是它（⟳ 点击瞬间的 bump 早于
    // 异步数据到达，仅 envstore_epoch 无页面监听 → 新数据到达后页面不重取、
    // 持旧 repoVersions 对象 → 安装用旧条目缺 url）
    AppStorage.setOrCreate('runtime_epoch', Date.now());
  }

  // ══════════════════ 别的进程改了已装状态（界面进程用） ══════════════════

  /** 上一次看到的安装账本、各运行时 current 链接、各已装包目录的修改时间；盯梢定时器的编号 */
  private static foreignStamp: string = '';
  private static foreignTimer: number = -1;

  /** 界面进程启动后调用：每 3 秒看一眼安装账本、各运行时的 current 链接、各已装包的目录、pip / npm 包目录、
   *  HarmonyBrew 本体和 ~/.zshrc（只取文件时间，不起进程）。托盘进程里执行的 MCP 安装 / 卸载 / 切换不会通知本进程，不盯的话已装快照和
   *  页面一直停在旧状态——C / C++ 页在 MCP 卸载 Make 之后仍显示 4.4.1 */
  static startForeignWatch(): void {
    if (EnvStore.foreignTimer >= 0) { return; }
    EnvStore.foreignStamp = EnvStore.foreignNow();
    EnvStore.foreignTimer = setInterval((): void => { EnvStore.foreignCheck(); }, 3000);
  }

  /** 主页面销毁时停掉盯梢 */
  static stopForeignWatch(): void {
    if (EnvStore.foreignTimer >= 0) {
      clearInterval(EnvStore.foreignTimer);
      EnvStore.foreignTimer = -1;
    }
  }

  private static foreignNow(): string {
    let s: string = '';
    try {
      const st: fs.Stat = fs.statSync(DevEnvRegistry.path());
      s += `${st.mtime}:${st.size};`;
    } catch (_) {
      s += 'x;';
    }
    for (let i = 0; i < RUNTIME_PKGS.length; i++) {
      // 链接自身的修改时间：重新建过链接（切换版本）才会变。没装的运行时没有链接：先判一次存在，
      // 不直接取时间（取不到时文件接口每 3 秒记一条错误日志，把真正的日志冲掉）
      const link: string = `${HOME}/usr/local/${RUNTIME_PKGS[i]}/current`;
      if (!fs.accessSync(link)) {
        s += 'x;';
        continue;
      }
      try {
        const lt: fs.Stat = fs.lstatSync(link);
        s += `${lt.mtime};`;
      } catch (_) {
        s += 'x;';
      }
    }
    // 版本目录的增删不一定经过安装账本（用户或别的程序直接在终端里复制、删除、改名版本目录）：
    // 看各个已装包目录自己的修改时间——目录里增加或减少条目时它会变（
    // 终端里复制出一个 Python 版本目录之后，停在语言页没有刷新）
    const names: string[] = Object.keys(EnvStore.installedCache);
    for (let i = 0; i < names.length; i++) {
      if (!/^[A-Za-z0-9._-]+$/.test(names[i])) { continue; }
      const dir: string = `${HOME}/usr/local/${names[i]}`;
      if (!fs.accessSync(dir)) {
        s += 'x;';
        continue;
      }
      try {
        const dt: fs.Stat = fs.statSync(dir);
        s += `${dt.mtime};`;
      } catch (_) {
        s += 'x;';
      }
    }
    // pip / npm 包的增删（如经 MCP 卸载 Conan）不改账本也不改版本链接：看活跃 Python 的
    // site-packages 和活跃 Node 的全局模块目录的修改时间（列一次目录、取几个文件时间）
    // 没装 Python / Node 时这些目录不存在：先判存在再取时间（取不到时文件接口每 3 秒记一条错误日志）
    const libDir: string = `${HOME}/usr/local/python/current/lib`;
    if (!fs.accessSync(libDir)) {
      s += 'x;';
    } else {
      try {
        // lib 下还有 libpython3.12.so 这类文件：只看目录，逐项取时间。整个循环不能包在一个
        // try 里：取第一个文件的时间就抛出（不是目录），site-packages 的时间就进不了盯梢范围
        const minors: string[] = fs.listFileSync(libDir);
        for (let i = 0; i < minors.length; i++) {
          try {
            if (!fs.statSync(`${libDir}/${minors[i]}`).isDirectory()) { continue; }
            const st: fs.Stat = fs.statSync(`${libDir}/${minors[i]}/site-packages`);
            s += `${st.mtime};`;
          } catch (_) {
            s += 'x;';
          }
        }
      } catch (_) {
        s += 'x;';
      }
    }
    const modDir: string = `${HOME}/usr/local/node/current/lib/node_modules`;
    if (!fs.accessSync(modDir)) {
      s += 'x;';
    } else {
      try {
        const st: fs.Stat = fs.statSync(modDir);
        s += `${st.mtime};`;
      } catch (_) {
        s += 'x;';
      }
    }
    // HarmonyBrew 本体的安装 / 卸载不改上面任何一项（它不进安装账本，也不动运行时目录）：看它的
    // 可执行文件在不在（经 MCP 卸载之后停在 HarmonyBrew 页，仍显示已安装）
    let hasBrew: boolean = false;
    try {
      hasBrew = fs.accessSync(`${HOME}/.harmonybrew/bin/brew`);
    } catch (_) {
      hasBrew = false;
    }
    s += hasBrew ? 'brew;' : 'nobrew;';
    // ~/.zshrc 被别的进程改写（MCP 切换 brew 优先、同步 shell 环境、安装 / 卸载工具）：
    // 环境变量页据此按文件现况重新加载（有未保存的修改时不重载）
    try {
      const zs: fs.Stat = fs.statSync(`${HOME}/.zshrc`);
      s += `${zs.mtime}:${zs.size};`;
    } catch (_) {
      s += 'x;';
    }
    // brew 优先的开关在别的进程（MCP）里切换：关闭时不改 ~/.zshrc，只改这个标记文件——
    // 环境变量页和 HarmonyBrew 页据它对齐开关的显示
    const marker: string = BrewPathPrefs.pathIn(EnvStore.filesDir);
    if (marker !== '') {
      // 看内容（就一个字符）而不是修改时间：开关连拨两次时文件时间可能只差不到一秒
      let mark: string = 'none';
      try {
        mark = fs.accessSync(marker) ? fs.readTextSync(marker).trim() : 'none';
      } catch (_) {
        mark = 'x';
      }
      s += `prio=${mark};`;
    }
    return s;
  }

  private static foreignCheck(): void {
    const now: string = EnvStore.foreignNow();
    if (now === EnvStore.foreignStamp) { return; }
    EnvStore.foreignStamp = now;
    // 账本或链接变了：不等 5 秒间隔，立即重扫。扫完纪元变化，页面重新检测
    EnvStore.ensureLocal(true);
  }

  /** 加载种子目录（rawfile 构建期快照；Index/TrayAbility 启动时传入 context 调一次） */
  static loadSeed(ctx: common.Context): void {
    // 记录沙箱目录（manifest 持久化缓存用）
    if (EnvStore.filesDir === '') {
      EnvStore.filesDir = ctx.filesDir;
    }
    if (EnvStore.seedLoaded) { return; }
    EnvStore.seedLoaded = true;
    try {
      const rm: resourceManager.ResourceManager = ctx.resourceManager;
      const raw: Uint8Array = rm.getRawFileContentSync('tool_catalog_seed.json');
      const text: string = util.TextDecoder.create('utf-8').decodeToString(raw);
      const json: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      const arr: Object[] = (json['tools'] as Object[]) ?? [];
      for (let i = 0; i < arr.length; i++) {
        const t: Record<string, Object> = arr[i] as Record<string, Object>;
        if (t === undefined || t === null) { continue; }
        const name: string = (t['name'] as string) ?? '';
        if (name === '') { continue; }
        EnvStore.seedNames.push(name);
        EnvStore.seedSummaries[name] = (t['summary'] as string) ?? '';
        EnvStore.seedCategories[name] = (t['category'] as string) ?? '其他工具';
      }
      hilog.info(0x0000, TAG, 'seed catalog loaded: %{public}d tools', EnvStore.seedNames.length);
      EnvStore.bump();
    } catch (e) {
      hilog.error(0x0000, TAG, 'seed load failed: %{public}s', `${e}`);
    }
  }

  // ══════════════════ 远程（纯 ArkTS http） ══════════════════

  /** manifest 全量目录（runtime + tool，73 包族）。
   *  两步拉取协议（CDN 提速改造后）：
   *  ① GET discovery（4KB，0.3s）→ catalog_fingerprints["manifest.json"].sha256
   *  ② 与本地缓存指纹一致 → 零流量结束（磁盘缓存已在内存）；不一致 → 拉 manifest.json.gz（18KB）本地 gunzip
   *  禁令：不裸拉 .json 本体；不依赖 Accept-Encoding（该 CDN 不协商）；不请求已删除的 catalog/versions.json
   */
  static ensureRemote(force: boolean = false): void {
    // 启动时先读磁盘缓存（上次拉取的旧数据）：页面立即可用，后台再拉新覆盖刷新
    EnvStore.loadDiskCache();
    const fresh: boolean = Date.now() - EnvStore.remoteAt < 10 * 60 * 1000;
    const has: boolean = Object.keys(EnvStore.remoteVersions).length > 0;
    if (!force && has && fresh) { return; }
    if (EnvStore.remoteLoading) { return; }
    EnvStore.remoteLoading = true;
    // 第一步：发现文档（含 CDN 文件指纹）
    DiscoveryService.resolve(null, (cfg: DiscoveryConfig) => {
      const fp: string = cfg.fingerprintOf('manifest.json');
      if (!force && fp !== '' && fp === EnvStore.cachedSha256 && EnvStore.remoteReady()) {
        // 指纹一致：零流量，现有数据视为新鲜
        EnvStore.remoteAt = Date.now();
        EnvStore.remoteLoading = false;
        hilog.info(0x0000, TAG, 'manifest fingerprint unchanged, zero traffic');
        EnvStore.bump();
        return;
      }
      EnvStore.fetchManifestGz(fp);
    });
  }

  /** 第二步：拉 manifest.json.gz → GunzipUtil 原生 GZip 解压（零 shell 依赖） */
  private static fetchManifestGz(expectSha256: string): void {
    const url = DiscoveryService.latest().resolveCatalogUrl('manifest.json', 'manifest.json.gz');
    if (url === '') {
      // base 拼装通道已日落：manifest 无 blob_sha = 发现服务未提供 manifest 的
      // blob 直连——fail loud（已向平台提需求：manifest.json 纳入 catalog_fingerprints）；
      // 30s 后随发现刷新重试（平台补上指纹即自愈）
      hilog.error(0x0000, TAG, 'manifest 无 blob_sha（catalog_fingerprints 未覆盖 manifest.json）——跳过本次拉取');
      EnvStore.remoteLoading = false;
      EnvStore.scheduleRetry();
      return;
    }
    const tmpGz = `${EnvStore.filesDir}/manifest.tmp.gz`;

    GunzipUtil.downloadAndGunzip(url, tmpGz).then((text: string) => {
      EnvStore.remoteLoading = false;
      if (text === '') {
        hilog.error(0x0000, TAG, 'manifest download+gunzip failed');
        EnvStore.scheduleRetry();
        return;
      }
      if (EnvStore.applyManifest(text)) {
        EnvStore.remoteAt = Date.now();
        hilog.info(0x0000, TAG, 'manifest loaded: %{public}d packages',
          Object.keys(EnvStore.remoteVersions).length);
        EnvStore.persistManifest(text);
        if (expectSha256 !== '') {
          EnvStore.persistSha256(expectSha256);
        }
        EnvStore.bump();
      } else {
        EnvStore.scheduleRetry();
      }
    });
  }

  private static scheduleRetry(): void {
    if (EnvStore.retried || EnvStore.remoteReady()) { return; }
    EnvStore.retried = true;
    hilog.warn(0x0000, TAG, 'manifest fetch failed, retry in 30s (seed catalog in use)');
    setTimeout(() => {
      EnvStore.retried = false;
      if (!EnvStore.remoteReady()) {
        EnvStore.ensureRemote(true);
      }
    }, 30000);
  }

  /** 磁盘缓存 → 内存（启动时一次；解析失败静默，继续走种子/网络）。
   *  应用数据目录里没有缓存时（应用卸载重装、数据被清空）读公共配置区的副本，读到就写回
   *  应用数据目录；反过来公共副本还没有（从旧版本升上来）就补一份 */
  private static loadDiskCache(): void {
    if (EnvStore.diskCacheTried || EnvStore.filesDir === '' || EnvStore.remoteReady()) { return; }
    EnvStore.diskCacheTried = true;
    try {
      const path: string = `${EnvStore.filesDir}/${MANIFEST_CACHE}`;
      if (!fs.accessSync(path)) {
        EnvStore.restoreFromPublic(path);
        if (!fs.accessSync(path)) { return; }
      }
      const text: string = fs.readTextSync(path);
      if (!EnvStore.applyManifest(text)) { return; }
      // 旧数据视为过期（remoteAt 保持 0）：立即渲染的同时后台拉新，新数据到达覆盖刷新
      // 同时读取缓存指纹（两步协议：指纹一致则后台比对零流量）
      try {
        const shaPath: string = `${EnvStore.filesDir}/${MANIFEST_CACHE}.sha256`;
        if (fs.accessSync(shaPath)) {
          EnvStore.cachedSha256 = fs.readTextSync(shaPath).trim();
        }
      } catch (_) {
      }
      // 应用数据目录里有、公共副本还没有（从旧版本升上来的安装）：补一份到公共配置区
      if (!fs.accessSync(PUBLIC_MANIFEST)) {
        EnvStore.persistPublic(text);
      }
      hilog.info(0x0000, TAG, 'manifest disk cache loaded (%{public}d bytes, fp=%{public}s)',
        text.length, EnvStore.cachedSha256 !== '' ? 'hit' : 'none');
      EnvStore.bump();
    } catch (e) {
      hilog.warn(0x0000, TAG, 'manifest disk cache read failed: %{public}s', `${e}`);
    }
  }

  /** 公共配置区的副本 → 应用数据目录（只写原文；副本对应的目录是不是最新的，联网后由发现
   *  服务的指纹比对决定）。副本不存在、读不出、写不进应用数据目录时什么都不做，本次照旧
   *  走种子目录和网络 */
  private static restoreFromPublic(path: string): void {
    try {
      if (!fs.accessSync(PUBLIC_MANIFEST)) { return; }
      const text: string = fs.readTextSync(PUBLIC_MANIFEST);
      if (text.trim() === '') { return; }
      if (!DevEnvPaths.writeFileExact(path, text)) { return; }
      hilog.info(0x0000, TAG, 'manifest restored from public copy (%{public}d bytes)', text.length);
    } catch (e) {
      hilog.warn(0x0000, TAG, 'manifest public copy read failed: %{public}s', `${e}`);
    }
  }

  /** manifest 原文 → 内存结构（磁盘缓存、公共副本与网络响应共用解析） */
  private static applyManifest(text: string): boolean {
    const versions: Record<string, RepoVersion[]> = {};
    const summaries: Record<string, string> = {};
    const homepages: Record<string, string> = {};
    const licenses: Record<string, string> = {};
    const maintainers: Record<string, string> = {};
    const categories: Record<string, string> = {};
    try {
      const json: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      const packages: Record<string, Object> = json['packages'] as Record<string, Object>;
      if (packages) {
        const names: string[] = Object.keys(packages);
        for (let i = 0; i < names.length; i++) {
          // 安全白名单：manifest 是远程数据，包名/版本/sha256
          // 字符集受限——防 shell 注入/symlink 穿越（5 个汇入点统一在此收口）
          if (!/^[A-Za-z0-9][A-Za-z0-9._+-]*$/.test(names[i])) { continue; }
          const pkg: Record<string, Object> = packages[names[i]] as Record<string, Object>;
          if (pkg === undefined || pkg === null) { continue; }
          summaries[names[i]] = (pkg['summary'] as string) ?? '';
          categories[names[i]] = (pkg['category'] as string) ?? '';
          homepages[names[i]] = (pkg['homepage'] as string) ?? '';
          licenses[names[i]] = (pkg['license'] as string) ?? '';
          maintainers[names[i]] = (pkg['maintainer'] as string) ?? '';
          const list: RepoVersion[] = [];
          const versionsRaw: Record<string, Object> = pkg['versions'] as Record<string, Object>;
          if (versionsRaw) {
            const keys: string[] = Object.keys(versionsRaw);
            for (let j = 0; j < keys.length; j++) {
              const info: Record<string, Object> = versionsRaw[keys[j]] as Record<string, Object>;
              if (!info) { continue; }
              const seg: string[] = keys[j].split('/');
              const sizeBytes: number = Number(`${info['size']}`) || 0;
              // 版本白名单（数字开头，字符集受限）
              const verClean: string = seg.length > 1 ? seg[seg.length - 1] : keys[j];
              if (!/^[0-9][0-9a-zA-Z._+-]*$/.test(verClean)) { continue; }
              // sha256 格式校验（64 位十六进制或空）
              const shaClean: string = (info['sha256'] as string) || '';
              if (shaClean !== '' && !/^[a-f0-9]{64}$/.test(shaClean)) { continue; }
              const rv: RepoVersion = {
                ver: verClean,
                kernel: seg.length > 1 ? seg[0] : '',
                sizeBytes: sizeBytes,
                sizeLabel: ArtifactsRepo.humanSize(sizeBytes),
                sha256: shaClean,
                path: (info['path'] as string) || '',
                provides: JSON.stringify(info['provides'] || []),
                // url 过 validUrl 白名单（https+host+字符校验）——
                // 恶意 manifest 可指向任意主机装任意二进制
                url: DiscoveryService.validUrl(info['url'] as string ?? '')
                  ? (info['url'] as string) : '',
                installRaw: info['install'] !== undefined ? JSON.stringify(info['install']) : '',
                activateRaw: info['activate'] !== undefined ? JSON.stringify(info['activate']) : '',
                uninstallRaw: info['uninstall'] !== undefined ? JSON.stringify(info['uninstall']) : '',
              };
              list.push(rv);
            }
          }
          versions[names[i]] = list;
        }
      }
    } catch (e) {
      hilog.error(0x0000, TAG, 'manifest parse failed: %{public}s', `${e}`);
      return false;
    }
    EnvStore.remoteVersions = versions;
    EnvStore.remoteSummaries = summaries;
    EnvStore.remoteHomepages = homepages;
    EnvStore.remoteLicenses = licenses;
    EnvStore.remoteMaintainers = maintainers;
    EnvStore.remoteCategories = categories;
    return true;
  }

  /** manifest 原文落盘：应用数据目录一份（下次启动先用旧数据），公共配置区一份（应用卸载
   *  重装后应用数据是空的，卸载配方从公共副本读回来）。都是临时文件写满、读回一致才改名
   *  顶替（DevEnvPaths.writeFileExact）——直接截断重写的话，写到一半失败（磁盘满 / IO 错误）
   *  留下的是半截 JSON，下次启动解析失败 */
  private static persistManifest(text: string): void {
    if (EnvStore.filesDir === '') { return; }
    if (!DevEnvPaths.writeFileExact(`${EnvStore.filesDir}/${MANIFEST_CACHE}`, text)) {
      hilog.warn(0x0000, TAG, 'manifest persist failed');
    }
    EnvStore.persistPublic(text);
  }

  /** 公共配置区的副本。目录建不出来（位置被同名文件占着）、文件写不满都只记日志：不影响
   *  本次使用（内存里已经是新目录），下次拉到目录再写 */
  private static persistPublic(text: string): void {
    try {
      DevEnvRegistry.ensureDir();
      if (!DevEnvPaths.writeFileExact(PUBLIC_MANIFEST, text)) {
        hilog.warn(0x0000, TAG, 'manifest public copy persist failed');
      }
    } catch (e) {
      hilog.warn(0x0000, TAG, 'manifest public copy persist failed: %{public}s', `${e}`);
    }
  }

  /** 缓存指纹落盘（与 manifest_cache.json 配套；两步协议零流量判定用；同样写满再顶替） */
  private static persistSha256(sha: string): void {
    EnvStore.cachedSha256 = sha;
    if (EnvStore.filesDir === '') { return; }
    DevEnvPaths.writeFileExact(`${EnvStore.filesDir}/${MANIFEST_CACHE}.sha256`, sha);
  }

  /** 某包族可装版本（降序；远程未加载完成时为空数组，页面按需展示加载态） */
  static available(pkg: string): RepoVersion[] {
    const list: RepoVersion[] | undefined = EnvStore.remoteVersions[pkg];
    return list ?? [];
  }

  /** 某版本的制品目录条目。目录里没有这个版本时（制品目录没有加载成功——离线、应用卸载
   *  重装后应用数据是空的；或者这个版本装过之后被下架）看安装账本：装的时候记下的清单快照
   *  里带着这个版本的安装、激活、卸载配方，按它照样能卸载、能切换。两边都查不到、或快照里
   *  没有卸载配方（旧版本登记的记录、别的应用登记的记录）时返回 null */
  static entryOf(pkg: string, ver: string): RepoVersion | null {
    const list: RepoVersion[] = EnvStore.available(pkg);
    for (let i = 0; i < list.length; i++) {
      if (list[i].ver === ver) { return list[i]; }
    }
    return EnvStore.fromSnapshot(DevEnvRegistry.find(pkg, ver));
  }

  /** 某包在制品目录里的条目，加上账本里有配方、目录里却查不到的已装版本（卸载收尾要按
   *  每个已装版本的安装配方摘行，目录里缺的版本从账本快照补） */
  static withLedger(pkg: string): RepoVersion[] {
    const list: RepoVersion[] = EnvStore.available(pkg).slice();
    const records: PkgRecord[] = DevEnvRegistry.findAll(pkg);
    for (let i = 0; i < records.length; i++) {
      let known: boolean = false;
      for (let k = 0; k < list.length; k++) {
        if (list[k].ver === records[i].ver) { known = true; break; }
      }
      if (known) { continue; }
      const rv: RepoVersion | null = EnvStore.fromSnapshot(records[i]);
      if (rv !== null) { list.push(rv); }
    }
    return list;
  }

  /** 账本记录里的清单快照 → 目录条目。快照里没有卸载配方的记录（DevBox 2.0.1 之前登记的、
   *  别的应用登记的）不算：按"目录里查不到"处理。安装地址不从快照走——要装就从制品目录取 */
  static fromSnapshot(rec: PkgRecord | null): RepoVersion | null {
    if (rec === null) { return null; }
    const snap: Record<string, Object> = rec.manifestSnapshot;
    if (snap === undefined || snap === null) { return null; }
    const un: string = EnvStore.snapText(snap['uninstall']);
    if (un === '') { return null; }
    const rv: RepoVersion = {
      ver: rec.ver,
      kernel: EnvStore.snapText(snap['kernel']),
      sizeBytes: Number(`${snap['size']}`) || 0,
      sizeLabel: '',
      sha256: EnvStore.snapText(snap['sha256']),
      path: EnvStore.snapText(snap['path']),
      provides: EnvStore.snapText(snap['provides']),
      url: '',
      installRaw: EnvStore.snapText(snap['install']),
      activateRaw: EnvStore.snapText(snap['activate']),
      uninstallRaw: un,
    };
    return rv;
  }

  /** 清单快照里的一个字段转成字符串（不是字符串的按空串） */
  private static snapText(v: Object | undefined): string {
    return typeof v === 'string' ? v : '';
  }

  /** 某包摘要（manifest 优先，未就绪回退种子） */
  static summary(pkg: string): string {
    const live: string = EnvStore.remoteSummaries[pkg];
    if (live !== undefined && live !== '') { return live; }
    return EnvStore.seedSummaries[pkg] ?? '';
  }

  static homepageOf(pkg: string): string { return EnvStore.remoteHomepages[pkg] ?? ''; }
  static licenseOf(pkg: string): string { return EnvStore.remoteLicenses[pkg] ?? ''; }
  static maintainerOf(pkg: string): string { return EnvStore.remoteMaintainers[pkg] ?? ''; }

  /** 远程目录是否已加载（manifest live 到达） */
  static remoteReady(): boolean {
    return Object.keys(EnvStore.remoteVersions).length > 0;
  }

  /** 制品目录是否刚从网络同步过（10 分钟内，与 ensureRemote 的新鲜窗口一致）。启动时读进来的
   *  磁盘缓存不算——那条路径 remoteAt 保持 0，等后台拉新覆盖。"目录里查不到某个版本"只有在
   *  目录新鲜时才作数（RuntimeMgr.recipeOf 据此跳过刷新与轮询） */
  static catalogFresh(): boolean {
    return Date.now() - EnvStore.remoteAt < 10 * 60 * 1000;
  }

  /** manifest 某包分类（'tool' | 'runtime' | ''） */
  static categoryOf(pkg: string): string {
    return EnvStore.remoteCategories[pkg] ?? '';
  }

  /** 语言名 → 包族键。
   *  'BiShengJDK'.toLowerCase()='bishengjdk'
   *  **不含 'java' 子串** → 只靠模糊匹配永远失配 → Java 卡恒显灰灯。
   *  所以用显式别名关键词表（语言名 → 在包族键中搜索的关键词列表），
   *  'java' → ['jdk', 'java']——'bishengjdk' 含 'jdk' 命中。
   *  将来加 OpenJDK/Temurin 也含 'jdk' → 自动命中，无需改代码。
   */
  private static LANG_ALIASES: Record<string, string[]> = {
    'java': ['jdk', 'java'],
  };

  static langKeyOf(lang: string): string {
    // 1. 精确匹配（大多数语言键 = 语言名：python/rust/node/lua/perl/php/go）
    if (EnvStore.remoteVersions[lang] !== undefined) { return lang; }
    // 2. 别名关键词（'java' → ['jdk', 'java']）
    const lower: string = lang.toLowerCase();
    const keywords: string[] = EnvStore.LANG_ALIASES[lower] ?? [lower];
    // 3. 模糊匹配：runtime 类包族键包含任一关键词
    const names: string[] = Object.keys(EnvStore.remoteVersions);
    for (let i = 0; i < names.length; i++) {
      const cat: string = EnvStore.remoteCategories[names[i]] ?? '';
      if (cat !== 'runtime') { continue; }
      const keyLower: string = names[i].toLowerCase();
      for (let j = 0; j < keywords.length; j++) {
        if (keyLower.indexOf(keywords[j]) >= 0) { return names[i]; }
      }
    }
    return lang;  // 无匹配则原样返回
  }

  /** 全部 tool 类包名（manifest 优先；未就绪回退种子目录——离线/慢网首屏秒开） */
  static toolNames(): string[] {
    if (EnvStore.remoteReady()) {
      const out: string[] = [];
      const names: string[] = Object.keys(EnvStore.remoteVersions);
      for (let i = 0; i < names.length; i++) {
        if (EnvStore.remoteCategories[names[i]] === 'tool') {
          out.push(names[i]);
        }
      }
      if (out.length > 0) { return out; }
    }
    return EnvStore.seedNames;
  }

  /** 某工具展示分类（种子映射，manifest 无分类字段） */
  static seedCategoryOf(pkg: string): string {
    return EnvStore.seedCategories[pkg] ?? '';
  }

  // ══════════════════ 本地（账本为源 + shell 纠正） ══════════════════

  /**
   * 刷新本地已装：读账本（权威）→ 异步纠正（active 链接 + 目录扫描补充外部安装）。
   * 账本读取本身是一次小文件 cat（元数据级）；纠正为两条批量简单命令。
   */
  static ensureLocal(force: boolean = false): void {
    if (!force && Date.now() - EnvStore.localAt < 5000) { return; }
    EnvStore.localAt = Date.now();

    // 1) 账本（我们保存的安装信息——判断是否存在的第一事实源）
    const minePkgs: Set<string> = new Set<string>();
    // 账本里有、本进程快照里还没有的版本：别的进程（应用页面）在那之后装过。版本号现在就能
    // 合入，活跃版本却要等下面的异步纠正（readlink）才有——纠正完成前的这一次查询会答
    // "已装、无活跃"（界面里装完 Python，马上经 MCP 查状态）。
    // 这些包同步读一次 current 链接
    const fresh: string[] = [];
    try {
      const records = DevEnvRegistry.all();
      for (let i = 0; i < records.length; i++) {
        minePkgs.add(records[i].name);
        const known: InstalledSnapshot | undefined = EnvStore.installedCache[records[i].name];
        if ((known === undefined || known.vers.indexOf(records[i].ver) < 0) &&
          fresh.indexOf(records[i].name) < 0) {
          fresh.push(records[i].name);
        }
        EnvStore.mergeInstalled(records[i].name, [records[i].ver]);
      }
    } catch (_) {
    }
    EnvStore.readActiveNow(fresh);

    // 2) 纠正：运行时包族 ∪ 账本包族 ∪ 快照里已有的包，两条批量命令（目录清单 + current 链接）
    const pkgs: string[] = [];
    for (let i = 0; i < RUNTIME_PKGS.length; i++) {
      pkgs.push(RUNTIME_PKGS[i]);
    }
    minePkgs.forEach((p: string) => {
      if (pkgs.indexOf(p) < 0) { pkgs.push(p); }
    });
    // 快照里记着、账本里已经没有的包也要重扫：卸载可能是在别的进程里做的（MCP 的 uninstall_tool 在托盘
    // 进程里执行），本进程的快照还留着旧版本——页面把"已卸载"显示成"已安装但没有检测到"，点刷新也
    // 改不过来。重扫后按目录实况回填，快照随之清空
    Object.keys(EnvStore.installedCache).forEach((p: string) => {
      if (pkgs.indexOf(p) < 0) { pkgs.push(p); }
    });
    EnvStore.correct(pkgs);
  }

  /** shell 纠正：目录存在性/外部安装补充 + active 链接（异步批量，完成后 bump）。
   *  清单在 shell 里取出的那一刻可能早于一次卸载的落盘（删目录期间），回调却晚于它——
   *  回填时跳过"扫描开始之后本进程改过"的包，否则刚卸掉的版本会被旧清单写回快照，
   *  连击卸载的下一个任务又把它算进剩余版本 */
  private static correct(pkgs: string[]): void {
    if (pkgs.length === 0) { return; }
    if (EnvStore.correcting) {
      for (let i: number = 0; i < pkgs.length; i++) {
        if (EnvStore.correctQueue.indexOf(pkgs[i]) < 0) { EnvStore.correctQueue.push(pkgs[i]); }
      }
      return;
    }
    EnvStore.correcting = true;
    const started: number = Date.now();
    const parts: string[] = [];
    for (let i = 0; i < pkgs.length; i++) {
      parts.push(`echo "${pkgs[i]}|$(ls '${HOME}/usr/local/${pkgs[i]}' 2>/dev/null | tr '\\n' ' ')|$(readlink '${HOME}/usr/local/${pkgs[i]}/current' 2>/dev/null)"`);
    }
    const script: string = parts.join('; ');
    const lines: string[] = [];
    DevTask.shell(script, (t: string, _e: boolean) => {
      lines.push(t);
    }, (_ok: boolean, _d: string) => {
      EnvStore.correcting = false;
      for (let i = 0; i < lines.length; i++) {
        const t: string = lines[i];
        const bar: number = t.indexOf('|');
        if (bar <= 0) { continue; }
        const pkg: string = t.substring(0, bar);
        const rest: string = t.substring(bar + 1);
        const bar2: number = rest.indexOf('|');
        if (bar2 < 0) { continue; }
        const dirsRaw: string = rest.substring(0, bar2).trim();
        const linkRaw: string = rest.substring(bar2 + 1).trim();

        // 目录 → 版本集合（过滤 current/隐藏项）
        const vers: string[] = [];
        const toks: string[] = dirsRaw.split(/\s+/);
        for (let j = 0; j < toks.length; j++) {
          const tk: string = toks[j].trim();
          if (tk !== '' && tk !== 'current' && !tk.startsWith('.')) {
            vers.push(tk);
          }
        }
        // active = 链接目标最后一段；悬挂（目标目录不在 vers）视为无活跃
        let active: string = '';
        if (linkRaw !== '') {
          const seg: string[] = linkRaw.split('/');
          const target: string = seg[seg.length - 1];
          if (vers.indexOf(target) >= 0) {
            active = target;
          }
        }
        // 扫描开始之后本进程改过这个包的快照（卸载 / 安装登记）：旧清单不覆盖
        const cur: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
        if (cur !== undefined && cur.updatedAt > started) { continue; }
        const snap: InstalledSnapshot = { vers: vers, active: active, updatedAt: Date.now() };
        EnvStore.installedCache[pkg] = snap;
      }
      EnvStore.bump();
      if (EnvStore.correctQueue.length > 0) {
        const again: string[] = EnvStore.correctQueue;
        EnvStore.correctQueue = [];
        EnvStore.correct(again);
      }
    });
  }

  /** 同步读一批包的 current 链接，把活跃版本直接记进快照（见 ensureLocal）。只在账本里出现
   *  本进程不知道的版本时调用，一条命令读完全部；读不出来时不动快照，交给异步纠正 */
  private static readActiveNow(pkgs: string[]): void {
    if (pkgs.length === 0) { return; }
    const parts: string[] = [];
    for (let i = 0; i < pkgs.length; i++) {
      parts.push(`echo "${pkgs[i]}|$(readlink '${HOME}/usr/local/${pkgs[i]}/current' 2>/dev/null)"`);
    }
    let out: string = '';
    try {
      out = execSync(parts.join('; ')) ?? '';
    } catch (_) {
      return;
    }
    const lines: string[] = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const bar: number = lines[i].indexOf('|');
      if (bar <= 0) { continue; }
      const pkg: string = lines[i].substring(0, bar);
      const linkRaw: string = lines[i].substring(bar + 1).trim();
      const snap: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
      if (snap === undefined || linkRaw === '') { continue; }
      const seg: string[] = linkRaw.split('/');
      const target: string = seg[seg.length - 1];
      if (snap.vers.indexOf(target) >= 0) {
        snap.active = target;
        // 算作本进程的一次改动：在途的旧清单不把它覆盖成"无活跃"
        snap.updatedAt = Date.now();
      }
    }
  }

  /** 账本记录合入缓存（仅补充，不覆盖纠正结果）。返回合入后的快照 */
  private static mergeInstalled(pkg: string, vers: string[]): InstalledSnapshot {
    let snap: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
    if (snap === undefined) {
      snap = { vers: [], active: '', updatedAt: Date.now() };
      EnvStore.installedCache[pkg] = snap;
    }
    for (let i = 0; i < vers.length; i++) {
      if (snap.vers.indexOf(vers[i]) < 0) {
        snap.vers.push(vers[i]);
        snap.updatedAt = Date.now();   // 算作本进程的一次改动：在途的旧清单不覆盖它
      }
    }
    return snap;
  }

  /** 安装完成登记（快照无该版本则合入）：装完立即 install 同版本应被
   *  already-installed 短路——否则重复走全量下载解压。
   *  activated：本次安装建出了 current 链接（首版设活跃）——活跃版本同步记下。只合入版本号的话，
   *  活跃版本要等异步纠正才出现：装完立刻查状态是"已装、无活跃"，调用方据此判断切换 / 卸载的
   *  后果会被误导 */
  static noteInstalled(pkg: string, ver: string, activated: boolean = false): void {
    const snap: InstalledSnapshot = EnvStore.mergeInstalled(pkg, [ver]);
    if (activated) {
      snap.active = ver;
      // 活跃版本变了也算本进程的一次改动：在途的目录清单（链接建出来之前取的、回填时写的
      // 是"无活跃"）不得把它覆盖回去——版本已在快照里时 mergeInstalled 不刷新时间戳，
      // 这一步要单独记
      snap.updatedAt = Date.now();
    }
    EnvStore.bump();
  }

  /** 切换活跃版本完成：快照里的活跃版本同步改过来。快照是进程内缓存，活跃版本靠异步纠正
   *  （shell readlink）回填——切换刚完成就查状态，拿到的是切换前的版本，再查一次才对
   *  （MCP switch_runtime 完成后立刻 get_runtime_status 仍报旧版本）。
   *  时间戳同步刷新：在途的目录清单（链接改之前取的）不得把旧活跃版本写回来 */
  static noteActive(pkg: string, ver: string): void {
    let snap: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
    if (snap === undefined) {
      snap = { vers: [], active: '', updatedAt: Date.now() };
      EnvStore.installedCache[pkg] = snap;
    }
    snap.active = ver;
    if (snap.vers.indexOf(ver) < 0) {
      snap.vers.push(ver);
    }
    snap.updatedAt = Date.now();
    EnvStore.bump();
  }

  /** 卸载完成失效单包快照：账本已删而 installedCache 残留旧版本时，
   *  随后的 install 会误判 already installed（MCP 卸载→安装连击）；
   *  置空快照（ArkTS 无 delete）→ 后续按未装处理，ensureLocal 异步重扫回写。
   *  keep：已知仍在装的版本（卸掉的不是最后一个版本、但切换活跃失败时传入剩余版本）——
   *  快照置空后、异步纠正回来之前，排队的下一次卸载会把剩余版本算成"没有"而摘掉配方行
   *  与 current */
  static invalidateInstalled(pkg: string, keep: string[] = []): void {
    EnvStore.installedCache[pkg] = { vers: keep.slice(), active: '', updatedAt: Date.now() };
    EnvStore.bump();
  }

  /** 卸掉的不是最后一个版本：从已装集合里同步去掉被卸的版本，活跃指向顶替者。
   *  noteInstalled 只增不减，被卸的版本要等异步目录纠正才消失——连击卸载下一个版本时
   *  （MCP uninstall_tool 逐版本、UI 上连点）remaining 会把已删的版本算进去，最后一个
   *  版本被当成"还有剩余"：配方行不摘，current 还会被切向已删除的版本 */
  static removeInstalled(pkg: string, ver: string, active: string): void {
    let snap: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
    if (snap === undefined) {
      snap = { vers: [], active: '', updatedAt: Date.now() };
      EnvStore.installedCache[pkg] = snap;
    }
    snap.vers = snap.vers.filter((v: string): boolean => v !== ver);
    snap.active = active;
    snap.updatedAt = Date.now();
    EnvStore.bump();
  }

  /** 本地已装快照（同步读缓存；未初始化时触发一次 ensureLocal） */
  static installed(pkg: string): InstalledSnapshot {
    const snap: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
    if (snap !== undefined) {
      return snap;
    }
    EnvStore.ensureLocal();
    const fallback: InstalledSnapshot | undefined = EnvStore.installedCache[pkg];
    return fallback ?? { vers: [], active: '', updatedAt: 0 };
  }

  // ══════════════════ 二级包管理器清单（shell 获取） ══════════════════

  /** pip/npm/brew 清单（各一条简单命令异步；5 分钟缓存） */
  static refreshEco(force: boolean = false): void {
    if (!force && Date.now() - EnvStore.ecoAt < 5 * 60 * 1000 && EnvStore.ecoAt > 0) { return; }
    EnvStore.ecoAt = Date.now();
    const pyBin: string = `${HOME}/usr/local/bin`;  // python 别名链目录（新制品 bin 仅版本化实体）

    const pipLines: string[] = [];
    DevTask.shell(`PATH='${pyBin}':$PATH pip list --format=freeze 2>/dev/null | head -50`,
      (t: string, _e: boolean) => { pipLines.push(t); },
      (_ok: boolean, _d: string) => {
        EnvStore.ecoPip = pipLines;
        EnvStore.bump();
      });

    const npmLines: string[] = [];
    // npm 入口统一 node + npm-cli.js（bin/npm 软链不可靠）
    const npmCmd = `'${HOME}/usr/local/node/current/bin/node' '${HOME}/usr/local/node/current/lib/node_modules/npm/bin/npm-cli.js'`;
    DevTask.shell(`${npmCmd} list -g --depth=0 2>/dev/null | tail -n +2 | head -100`,
      (t: string, _e: boolean) => { npmLines.push(t); },
      (_ok: boolean, _d: string) => {
        EnvStore.ecoNpm = npmLines;
        EnvStore.bump();
      });

    const brewLines: string[] = [];
    // 密封环境+--versions：官方入口，与终端同一个包目录（被 2.0.0 分裂的机器在密封前缀里
    // 自动并回，见 BrewEnv 注释）
    DevTask.shell(`${BrewEnv.env()} brew list --versions --formulae 2>/dev/null`,
      (t: string, _e: boolean) => { brewLines.push(t); },
      (_ok: boolean, _d: string) => {
        EnvStore.ecoBrew = brewLines.map((s: string): string => s.trim()).filter((s: string): boolean => s !== '');
        EnvStore.bump();
      });
  }

  static ecoPipList(): string[] { return EnvStore.ecoPip; }
  static ecoNpmList(): string[] { return EnvStore.ecoNpm; }
  static ecoBrewList(): string[] { return EnvStore.ecoBrew; }

  // ══════════════════ 手动刷新 ══════════════════

  /** 全量刷新（顶栏刷新按钮）：远程目录 + 本地纠正 + 二级包清单 */
  static refreshAll(): void {
    EnvStore.ensureRemote(true);
    EnvStore.ensureLocal(true);
    EnvStore.refreshEco(true);
    // 生态 catalog 同刷（⟳ 语义补全：跳过 loaded 守卫强制重拉并落盘）
    PyCatalogService.refresh();
    PyVersionsService.refresh();
    NpmCatalogService.refresh();
    ConanCatalogService.refresh();
  }
}
