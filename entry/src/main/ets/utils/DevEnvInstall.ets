/**
 * DevEnvInstall —— 安装协议通用步骤执行器
 *
 * 协议：docs/安装协议与制品规范.md（唯一协议，无兼容层）
 * - manifest 每版本条目提供 install / activate / uninstall 声明式步骤
 * - 执行器按 action 词表实现，零语言特判、零推测；配方缺失即失败（责任方修配方）
 * - 占位符封闭词表：{name} {version} {kernel} {prefix} {home} {major_minor}
 *
 * action 词表：download / verify_sha256 / normalize / extract / chmod_bin /
 *   symlink(condition) / link_bin(links) / ensurepip / shell_rc(block_id) /
 *   exec_check(expect_stdout_prefix) / file_check(expect: exists|executable|elf,
 *   distro dec4f52 协议第 16 词——文件系统级探测，沙箱免疫) / provision / remove_dir
 */
import fs from '@ohos.file.fs';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { execSync, execAsync, cancel } from 'libdevbox_native.so';
import { DevEnvPaths } from './DevEnvPaths';
import { BusinessError } from '@kit.BasicServicesKit';
import { DevEnvHeal } from './DevEnvHeal';
import { DevEnvRegistry } from './DevEnvRegistry';
import { RepoVersion } from './ArtifactsRepo';
import { EnvStore } from './EnvStore';
import { DevTask } from './DevTask';
import Logger from './Logger';
import { DevDownload } from './DevDownload';
import statfs from '@ohos.file.statvfs';
import { DiscoveryService } from './DiscoveryService';
import { NativeExtract } from './NativeExtract';

const HOME = '/storage/Users/currentUser';
const TMP_DIR = `${HOME}/tmp`;

// ─── 协议类型 ─────────────────────────────────────────────

export interface StepSpec {
  id: string;
  action: string;
  title: string;
  weight: number;
  optional?: boolean;
  params: Record<string, Object>;
}

export interface Recipe {
  prefix: string;      // 已解析占位符
  steps: StepSpec[];
}

/** activate 段（仅 steps） */
export interface ActivateSpec {
  steps: StepSpec[];
}

/** uninstall 段 */
export interface UninstallSpec {
  steps: StepSpec[];
  autoActivate: string;      // 'highest_remaining' | 'none'
  onLastRemoved: string;     // 'clear_current_and_block' | 'none'
}

/** 卸载收尾要摘的托管块配方行 */
export interface UninstallRc {
  lines: string[];          // 被卸载版本的安装配方里 shell_rc 写进托管块的行（占位符已解析）
  shared: string[] | null;  // 其他仍装着的包的配方也会写的行（不摘）；null = 配方查不全，一行都不摘
  ownUnknown: boolean;      // 本工具某个版本的安装配方解析失败：它写进块的行摘不到，回执里要说明
}

export interface InstallOp {
  kind: 'install';
  name: string;
  ver: string;
  url: string;
  sha256: string;
  size: number;
  recipe: Recipe;
}

export interface UninstallOp {
  kind: 'uninstall';
  name: string;
  ver: string;
  remaining: string[];
  activeBefore: string;     // 卸载开始时的活跃版本（回执区分"已切至"与"仍为"）
  spec: UninstallSpec;
  activateOf: (ver: string) => ActivateSpec | null;  // 剩余版本 → 其 activate 配方（auto_activate 用）
  rc: UninstallRc;
  orphan: boolean;          // 被卸的版本不在制品目录里（没有配方可查）：按通用目录清理卸载
}

export interface InstallProgress {
  step: number;         // 1-based
  totalSteps: number;
  text: string;
  percent: number;      // 0-100 全局（按 weight 归一；下载步内细分）
}

export type ProgressCallback = (p: InstallProgress) => void;
export type DoneCallback = (success: boolean, message: string) => void;

// ─── 配方解析（manifest JSON → Recipe） ────────────────────

export class RecipeParser {

  /** manifest 条目 install/activate/uninstall 原文 → Recipe；不合规返回 null */
  static parse(kind: 'install' | 'activate' | 'uninstall', raw: string,
    name: string, ver: string, kernel: string): Recipe | ActivateSpec | UninstallSpec | null {
    if (raw === '') { return RecipeParser.reject(kind, name, ver, '条目为空'); }
    let json: Record<string, Object> = {};
    try {
      json = JSON.parse(raw) as Record<string, Object>;
    } catch (e) {
      return RecipeParser.reject(kind, name, ver, `不是合法 JSON（${e}）`);
    }
    // 条目不是对象（"null"、数字、字符串…）或 prefix 不是字符串：按不合规处理。卸载收尾对每个
    // 已装版本都调 parse——这里抛异常会把任务体打断
    if (json === null || typeof json !== 'object') {
      return RecipeParser.reject(kind, name, ver, '条目不是 JSON 对象');
    }
    const rawPrefix: Object = json['prefix'] ?? `{home}/usr/local/{name}/{version}`;
    if (typeof rawPrefix !== 'string') {
      return RecipeParser.reject(kind, name, ver, 'prefix 不是字符串');
    }
    const prefixTpl: string = rawPrefix as string;
    const prefix: string = RecipeParser.resolve(prefixTpl, name, ver, kernel, '');
    const stepsArr: Object[] = (json['steps'] as Object[]) ?? [];
    const steps: StepSpec[] = [];
    for (let i = 0; i < stepsArr.length; i++) {
      const s: Record<string, Object> = stepsArr[i] as Record<string, Object>;
      if (s === undefined || s === null) { continue; }
      // 字段类型校验：action / params / id / title 不能只做"缺了给默认值"，
      // 类型不对的值（action 是数字、params 是字符串…）若照单全收，留到执行时才以"不支持的动作"
      // 失败，或被当成空参数静默跳过——在这里就按不合规拒掉，原因写进告警
      if (s['id'] !== undefined && s['id'] !== null && typeof s['id'] !== 'string') {
        return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步 id 不是字符串`);
      }
      if (s['title'] !== undefined && s['title'] !== null && typeof s['title'] !== 'string') {
        return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步 title 不是字符串`);
      }
      if (s['action'] !== undefined && s['action'] !== null && typeof s['action'] !== 'string') {
        return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步 action 不是字符串`);
      }
      if (s['params'] !== undefined && s['params'] !== null
        && (typeof s['params'] !== 'object' || Array.isArray(s['params']))) {
        return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步 params 不是对象`);
      }
      // weight 只影响进度条的步长：不是有限正数（字符串 / 负数 / NaN）时回退默认步长，不因此拒绝
      // 整个配方（"abc" 这类值若直接采用，进度会累加出 NaN）
      const rawWeight: Object = s['weight'] ?? 5;
      let weight: number = 5;
      if (typeof rawWeight === 'number' && Number.isFinite(rawWeight as number) && (rawWeight as number) > 0) {
        weight = rawWeight as number;
      } else if (s['weight'] !== undefined && s['weight'] !== null) {
        hilog.warn(0x0000, 'testTag', '[recipe] %{public}s %{public}s 的 %{public}s 配方第 %{public}d 步 weight 不是正数，按默认步长 5 处理',
          name, ver, kind, i + 1);
      }
      const step: StepSpec = {
        id: (s['id'] as string) ?? `step${i + 1}`,
        action: (s['action'] as string) ?? '',
        title: (s['title'] as string) ?? (s['action'] as string) ?? '',
        weight: weight,
        optional: s['optional'] === true,
        params: (s['params'] as Record<string, Object>) ?? {},
      };
      if (step.action === '') { return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步缺少 action`); }  // action 必填
      // shell_rc 的 lines 写了却不是数组、或元素不是字符串：配方畸形，在这里就拒掉——留到卸载
      // 收尾读配方行时才出错就晚了；非字符串元素（数字 / 对象）若放行，会被
      // 模板字符串直接拼进 ~/.zshrc，对象会落成一行 "[object Object]"
      if (step.action === 'shell_rc') {
        const lines: Object = step.params['lines'];
        if (lines !== undefined && !RecipeParser.isStringArray(lines)) {
          return RecipeParser.reject(kind, name, ver, `第 ${i + 1} 步 shell_rc 的 lines 不是字符串数组`);
        }
      }
      steps.push(step);
    }
    if (steps.length === 0) { return RecipeParser.reject(kind, name, ver, 'steps 为空'); }
    if (kind === 'install') {
      return { prefix: prefix, steps: steps } as Recipe;
    }
    if (kind === 'activate') {
      return { steps: steps } as ActivateSpec;
    }
    // 卸载段的两个开关只认协议里的两个取值：写错 / 类型不对的值不能静默当成 none——那样该切回
    // 剩余版本时不切、该清托管块时不清，没有任何提示
    const autoActivate: Object = json['auto_activate'] ?? 'none';
    if (typeof autoActivate !== 'string' || (autoActivate !== 'highest_remaining' && autoActivate !== 'none')) {
      return RecipeParser.reject(kind, name, ver, 'auto_activate 取值不合规（应为 highest_remaining 或 none）');
    }
    const onLastRemoved: Object = json['on_last_removed'] ?? 'none';
    if (typeof onLastRemoved !== 'string'
      || (onLastRemoved !== 'clear_current_and_block' && onLastRemoved !== 'none')) {
      return RecipeParser.reject(kind, name, ver,
        'on_last_removed 取值不合规（应为 clear_current_and_block 或 none）');
    }
    return {
      steps: steps,
      autoActivate: autoActivate as string,
      onLastRemoved: onLastRemoved as string,
    } as UninstallSpec;
  }

  /** 配方不合规：把真实原因记进日志再返回 null。调用方对外的说法只有"manifest 未提供 … 的配方
   *  （已刷新重试）"，平台照着它去查制品目录会对不上——
   *  其实是条目里哪一项不合规 */
  private static reject(kind: string, name: string, ver: string, reason: string): Recipe | ActivateSpec | UninstallSpec | null {
    hilog.warn(0x0000, 'testTag', '[recipe] %{public}s %{public}s 的 %{public}s 配方不合规，按缺失处理：%{public}s',
      name, ver, kind, reason);
    return null;
  }

  /** shell_rc 的 lines 合法形态：字符串数组（空数组也算；undefined 由调用方另行处理） */
  static isStringArray(v: Object): boolean {
    if (!Array.isArray(v)) { return false; }
    const arr: Object[] = v as Object[];
    for (let i = 0; i < arr.length; i++) {
      if (typeof arr[i] !== 'string') { return false; }
    }
    return true;
  }

  /** 安装配方里写进 DevBox 托管块的 shell_rc 行（占位符已解析）——卸载收尾按行摘除用。
   *  只认托管块的 block_id（ohpcd devenv，旧版的 devbox 同样对待，与写入时的识别规则一致）：
   *  其他 block_id 由各自整块替换，不归托管块管 */
  static shellRcLines(name: string, ver: string, recipe: Recipe): string[] {
    const out: string[] = [];
    for (const s of recipe.steps) {
      if (s.action !== 'shell_rc' || !DevEnvPaths.isManagedBlockId((s.params['block_id'] as string) ?? '')) {
        continue;
      }
      const raw: Object = s.params['lines'] ?? [];
      // lines 不是字符串数组（配方畸形）时跳过这一步并告警：for…of 到这里才出错，卸载收尾会变成
      // "卸载失败"，安装失败回滚路径上更是落在异步回调里
      if (!RecipeParser.isStringArray(raw)) {
        hilog.warn(0x0000, 'testTag', '[recipe] shell_rc 的 lines 不是字符串数组，已忽略：%{public}s %{public}s', name, ver);
        continue;
      }
      const arr: Object[] = raw as Object[];
      for (const l of arr) {
        out.push(RecipeParser.resolve(`${l}`, name, ver, '', recipe.prefix).trim());
      }
    }
    return out;
  }

  /** 其他仍装着的包（账本里除 except 之外，含其他应用装的）的安装配方写进托管块的行。
   *  配方取制品目录里的条目，目录里没有的已装版本取安装账本的清单快照（EnvStore.withLedger）。
   *  卸载 / 回滚收尾据此判断哪些行是共有的（如 curl / git / node 都写的 SSL_CERT_DIR）——共有行不摘。
   *  任一已装包在仓库里查不到配方、或某个版本的配方解析失败 → null：共有关系判不全时
   *  调用方一行配方行都不摘（宁可留残骸，也不误摘别的工具还在用的行） */
  static sharedShellRcLines(except: string): string[] | null {
    // 账本在却读不出（IO 错误 / 权限 / 内容不合法）：all() 只能回答"没有记录"，照此会把本工具的
    // 配方行当成没有别的工具共用而全部摘掉——按"判不全时一行不摘"处理
    if (!DevEnvRegistry.readable()) {
      hilog.warn(0x0000, 'testTag', '[uninstall] 安装账本读不出，共有行判不全，不摘配方行');
      return null;
    }
    const names: string[] = [];
    for (const r of DevEnvRegistry.all()) {
      if (r.name !== except && names.indexOf(r.name) < 0) { names.push(r.name); }
    }
    const out: string[] = [];
    for (let n = 0; n < names.length; n++) {
      const list: RepoVersion[] = EnvStore.withLedger(names[n]);
      if (list.length === 0) {
        hilog.warn(0x0000, 'testTag', '[uninstall] 已装包 %{public}s 不在制品目录里，共有行判不全，不摘配方行', names[n]);
        return null;
      }
      for (let i = 0; i < list.length; i++) {
        const inst: Object | null = RecipeParser.parse('install', list[i].installRaw, names[n],
          list[i].ver, list[i].kernel);
        if (inst === null) {
          hilog.warn(0x0000, 'testTag', '[uninstall] %{public}s %{public}s 安装配方解析失败，共有行判不全，不摘配方行',
            names[n], list[i].ver);
          return null;
        }
        const ls: string[] = RecipeParser.shellRcLines(names[n], list[i].ver, inst as Recipe);
        for (let k = 0; k < ls.length; k++) {
          if (out.indexOf(ls[k]) < 0) { out.push(ls[k]); }
        }
      }
    }
    return out;
  }

  /** 托管块里的某一行是哪个已安装包的安装配方写的：与各已装包（按安装记录里的版本）配方的 shell_rc 行
   *  逐字对照，返回第一个匹配的包名；没有匹配的返回空串。只用来给值里没有路径的行标来源
   *  （如 `export LLD_AUTOSIGN=1` 按路径认不出属于谁）。安装记录读不出、某个版本查不到配方时，
   *  这些包不参与比对（结果只影响显示） */
  static shellRcOwnerOf(line: string): string {
    if (line === '') { return ''; }
    for (const r of DevEnvRegistry.all()) {
      const list: RepoVersion[] = EnvStore.available(r.name);
      let rv: RepoVersion | null = null;
      for (let i = 0; i < list.length; i++) {
        if (list[i].ver === r.ver) { rv = list[i]; }
      }
      // 制品目录里没有这个版本：看安装账本的清单快照
      if (rv === null) { rv = EnvStore.fromSnapshot(r); }
      if (rv === null) { continue; }
      const inst: Object | null = RecipeParser.parse('install', rv.installRaw, r.name, r.ver, rv.kernel);
      if (inst === null) { continue; }
      if (RecipeParser.shellRcLines(r.name, r.ver, inst as Recipe).indexOf(line) >= 0) { return r.name; }
    }
    return '';
  }

  /** 占位符解析（封闭词表 + ~/ 前缀展开——Unix 标准语义） */
  static resolve(tpl: string, name: string, ver: string, kernel: string, prefix: string): string {
    const segs: string[] = ver.split('.');
    const mm: string = segs.length >= 2 ? `${segs[0]}.${segs[1]}` : ver;
    let out: string = tpl
      .replace(/\{name\}/g, name)
      .replace(/\{version\}/g, ver)
      .replace(/\{kernel\}/g, kernel)
      .replace(/\{prefix\}/g, prefix)
      .replace(/\{home\}/g, HOME)
      .replace(/\{major_minor\}/g, mm);
    // 路径起始 ~/ 展开为主目录（平台部分条目用 ~ 替代 {home}，标准 Unix 语义）
    if (out.startsWith('~/')) {
      out = HOME + out.substring(1);
    }
    return out;
  }
}

// ─── 安装执行器 ───────────────────────────────────────────

export class DevEnvInstall {

  /** 语义化版本比较（降序；RuntimeMgr.verCmp 同款本地实现——避免循环依赖；跨类调用故非 private） */
  static verCmpDesc(a: string, b: string): number {
    const pa: string[] = a.replace(/[^0-9.].*$/, '').split('.');
    const pb: string[] = b.replace(/[^0-9.].*$/, '').split('.');
    const n: number = Math.max(pa.length, pb.length);
    for (let i = 0; i < n; i++) {
      const x: number = Number(pa[i]) || 0;
      const y: number = Number(pb[i]) || 0;
      if (x !== y) { return y - x; }
    }
    return 0;
  }

  private static op: InstallOp | null = null;
  private static progressCb: ProgressCallback | null = null;
  private static doneCb: DoneCallback | null = null;
  private static cancelled: boolean = false;
  // 本次安装的 shell_rc 步骤已把配方行写进托管块：之后失败回滚时要按卸载收尾的同一套逻辑摘掉
  private static rcApplied: boolean = false;
  private static asyncHandle: object | null = null;
  private static stepIdx: number = 0;          // 当前步骤下标（0-based）
  private static totalWeight: number = 0;
  private static doneWeight: number = 0;
  // 本次安装的 symlink 步骤建出了 current 链接（首版设活跃）：装完后把快照的活跃版本同步记下。
  // 装完若只合入版本号，活跃版本要等异步纠正才出现——装完立刻查状态是"已装、无活跃"
  // （全新安装首版后 get_runtime_status 的 active 为空）
  private static activated: boolean = false;

  static install(op: InstallOp, onProgress: ProgressCallback, onDone: DoneCallback): void {
    if (op.recipe.steps.length === 0) {
      onDone(false, 'manifest 未提供 install 配方');
      return;
    }
    DevEnvInstall.op = op;
    DevEnvInstall.progressCb = onProgress;
    DevEnvInstall.doneCb = onDone;
    DevEnvInstall.cancelled = false;
    DevEnvInstall.rcApplied = false;
    DevEnvInstall.stepIdx = -1;
    DevEnvInstall.totalWeight = 0;
    DevEnvInstall.doneWeight = 0;
    DevEnvInstall.activated = false;
    for (const s of op.recipe.steps) { DevEnvInstall.totalWeight += Math.max(1, s.weight); }
    DevEnvInstall.next();
  }

  static cancel(): void {
    DevEnvInstall.cancelWith('已取消');
  }

  /** 带自定义消息的取消（准备超时自动取消等场景；消息经 onDone toast 直达用户） */
  static cancelWith(message: string): void {
    DevEnvInstall.cancelled = true;
    hilog.info(0x0000, 'testTag', 'DevEnvInstall.cancel(%{public}s)', message.substring(0, 20));
    if (DevEnvInstall.asyncHandle !== null) {
      try { cancel(DevEnvInstall.asyncHandle); } catch (_) {
      }
      DevEnvInstall.asyncHandle = null;
    }
    // 下载中取消：remove agent 任务（防后台继续占带宽）
    // agent remove 后 completed/failed 都不回调——attempt 的 finish 永不触发——
    // busy 卡死+后续安装直接闪退。cancel 不依赖下载回调链，直接 finish 走取消收尾
    DevDownload.cancelCurrent();
    DevEnvInstall.finish(false, message);
  }

  private static next(): void {
    if (DevEnvInstall.cancelled || DevEnvInstall.op === null) { return; }
    DevEnvInstall.stepIdx += 1;
    const steps: StepSpec[] = DevEnvInstall.op.recipe.steps;
    if (DevEnvInstall.stepIdx >= steps.length) {
      // 假绿兜底：manifest 无 exec_check 的包，link_bin 声明的命令
      // 链可能从未生效（go/lua/psmisc/unzip 型——六步全绿账本 active，命令敲不了）。
      // 对声明的 bin 链逐个探测「存在 + 执行位」，MISSING/NOEXEC 判失败走回滚。
      // 不执行命令本体（--version 非 0 的正常差异不误伤），动态库加载类失败仍由
      // manifest exec_check 把关（如 python 3.13.16）。
      const badLink: string = DevEnvInstall.verifyLinkedBins();
      hilog.info(0x0000, 'testTag', '[verify-install] linkedBins=%{public}s pkg=%{public}s', badLink === '' ? 'OK' : badLink, DevEnvInstall.op.name);
      if (badLink !== '') {
        DevEnvInstall.finish(false, `[verify-install] ${badLink}`);
        return;
      }
      // 快照登记：装完立即 install 同版本应被 already-installed 短路；建出了 current 链接时活跃版本一并记下
      EnvStore.noteInstalled(DevEnvInstall.op.name, DevEnvInstall.op.ver, DevEnvInstall.activated);
      DevEnvInstall.finish(true, `${DevEnvInstall.op.name} ${DevEnvInstall.op.ver} 安装完成`);
      return;
    }
    const step: StepSpec = steps[DevEnvInstall.stepIdx];
    DevEnvInstall.report(`${step.title}…`);
    DevEnvInstall.dispatch(step);
  }

  /** 探测全部 link_bin 声明链 + 语言运行时主命令：MISSING=链未建立 /
   *  NOEXEC=不可执行；空串=全部通过。语言运行时必须探主命令——go/lua 型假绿
   *  的 manifest 无 link_bin 步骤，只探声明链对它们无效 */
  private static verifyLinkedBins(): string {
    const op = DevEnvInstall.op!;
    for (const s of op.recipe.steps) {
      if (s.action !== 'link_bin') { continue; }
      const links: Object[] = (s.params['links'] as Object[]) ?? [];
      for (const l of links) {
        const pair: Record<string, Object> = l as Record<string, Object>;
        const to: string = RecipeParser.resolve((pair['to'] as string) ?? '', op.name, op.ver, '', op.recipe.prefix);
        if (to === '') { continue; }
        let verdict = '';
        try {
          verdict = (execSync(
            `if [ ! -e '${to}' ]; then echo MISSING; elif [ ! -x '${to}' ]; then echo NOEXEC; else echo OK; fi`) ?? '').trim();
        } catch (_) {
          verdict = 'MISSING';
        }
        if (verdict === 'MISSING') {
          return `命令链未建立：${to}（manifest link_bin 声明与制品不符，请核查制品 bin 布局）`;
        }
        if (verdict === 'NOEXEC') {
          return `命令不可执行：${to}（缺执行位或动态加载器不匹配）`;
        }
      }
    }
    // 语言运行时主命令兜底：链存在且**运行输出含版本数字**（go/lua 型假绿 =
    // 链在但跑起来静默失败/报错——文件级 -e/-x 拦不住；"有输出"也不可靠，
    // PATH 畸形时 not found 的错误文本同样是输出——判定锚定版本数字本身）
    const mainProbe: Record<string, string> = {
      'python': 'python3 --version', 'BiShengJDK': 'java -version', 'rust': 'rustc --version',
      'node': 'node --version', 'lua': 'lua -v', 'perl': 'perl -v', 'php': 'php --version',
      'go': 'go version',
    };
    const probeSpec: string | undefined = mainProbe[op.name];
    if (probeSpec !== undefined) {
      const cmdName: string = probeSpec.split(' ')[0];
      const probeArgs: string = probeSpec.substring(cmdName.length);
      const to: string = `${HOME}/usr/local/bin/${cmdName}`;
      let linkVerdict = '';
      try {
        linkVerdict = (execSync(
          `if [ ! -e '${to}' ]; then echo MISSING; elif [ ! -x '${to}' ]; then echo NOEXEC; fi`) ?? '').trim();
      } catch (_) {
        linkVerdict = 'MISSING';
      }
      if (linkVerdict === 'MISSING') {
        return `运行时主命令链未建立：${to}（manifest 缺 link_bin 步骤，请核查制品 manifest）`;
      }
      if (linkVerdict === 'NOEXEC') {
        return `运行时主命令不可执行：${to}（缺执行位或动态加载器不匹配）`;
      }
      // 绝对路径执行（不依赖 PATH——PATH 构造畸形时 not found 文本也会被
      // "有输出"误判为通过，唯一可靠锚点是版本数字）
      let probeOut = '';
      try {
        probeOut = (execSync(
          `'${to}' ${probeArgs} 2>&1 | head -c 120`) ?? '').trim();
      } catch (_) {
        probeOut = '';
      }
      hilog.info(0x0000, 'testTag', '[verify-install] probe %{public}s %{public}s -> %{public}s',
        to, probeArgs, probeOut === '' ? '(empty)' : probeOut.substring(0, 60));
      if (!/\d+\.\d+/.test(probeOut)) {
        return `运行时主命令验证失败：${to} ${probeArgs} 输出异常（${probeOut.slice(0, 60) || '无输出'}）`;
      }
    }
    return '';
  }

  private static report(text: string, stepInnerPct: number = -1): void {
    // 跨进程锁心跳（progress 持续更新 mtime——2GB 下载>90s 时 MCP 不误判空闲；
    // 不调 RuntimeMgr（循环依赖）——锁文件直写）
    try {
      const ctx: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('ui_context_ctx');
      if (ctx !== undefined && ctx !== null && DevEnvInstall.op !== null) {
        const f = fs.openSync(`${ctx.filesDir}/busy.lock`, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
        fs.writeSync(f.fd, `${DevEnvInstall.op.name}|${DevEnvInstall.op.ver}|${Date.now()}`);
        fs.closeSync(f.fd);
      }
    } catch (_) {
    }
    if (DevEnvInstall.progressCb === null || DevEnvInstall.op === null) { return; }
    const steps: StepSpec[] = DevEnvInstall.op.recipe.steps;
    const step: StepSpec = steps[DevEnvInstall.stepIdx];
    const w: number = Math.max(1, step.weight);
    const inner: number = stepInnerPct >= 0 ? Math.min(1, Math.max(0, stepInnerPct / 100)) : 0;
    const pct: number = Math.min(100,
      Math.round((DevEnvInstall.doneWeight + w * inner) / DevEnvInstall.totalWeight * 100));
    DevEnvInstall.progressCb({
      step: DevEnvInstall.stepIdx + 1,
      totalSteps: steps.length,
      text: text,
      percent: pct,
    });
  }

  private static stepDone(skipped: boolean = false): void {
    // 迟到回调：op 已被 finish 清（取消或正常完成后）→ 无活跃安装 → 跳过
    // （只在 cancelled 时才拦不够——正常完成后的迟到 cp 回调会穿透 crash）
    if (DevEnvInstall.op === null) { return; }
    const steps: StepSpec[] = DevEnvInstall.op!.recipe.steps;
    if (!skipped) {
      DevEnvInstall.doneWeight += Math.max(1, steps[DevEnvInstall.stepIdx].weight);
    }
    DevEnvInstall.next();
  }

  private static stepFail(step: StepSpec, msg: string): void {
    // 迟到回调：op 已被 finish 清 → 无活跃安装 → 跳过（不管 cancelled——
    // 正常完成后的迟到失败回调同样需要拦截）
    if (DevEnvInstall.op === null) { return; }
    if (step.optional) {
      DevEnvInstall.report(`（可选步骤跳过：${msg}）`);
      DevEnvInstall.stepDone();
      return;
    }
    DevEnvInstall.finish(false, `[${step.id}] ${msg}`);
  }

  /** 工具目录里除指定版本之外的其他版本目录（不认 current 和点开头的条目）；目录读不出时
   *  按没有别的版本处理 */
  private static otherVersionsOnDisk(name: string, ver: string): string[] {
    const out: string[] = [];
    try {
      const names: string[] = fs.listFileSync(`${HOME}/usr/local/${name}`);
      for (const n of names) {
        if (n === ver || n === 'current' || n.startsWith('.')) { continue; }
        out.push(n);
      }
    } catch (_) {
    }
    return out;
  }

  private static finish(success: boolean, message: string): void {
    hilog.info(0x0000, 'testTag', 'DevEnvInstall.finish(%{public}s, %{public}s)',
      `${success}`, message.substring(0, 30));
    // 失败回滚：不留半拉子残骸（目录+current 链残留会被目录扫描误判"已安装+活跃"——
    // 如 3.12.9 失败于第5步，前4步产物残留致界面假已装）。
    // ① 空父目录 rmdir
    // （残骸父目录被 probeAll 目录名探测误判"已装"）；② current 断链后经
    // current 的 bin 软链必悬空，一并收走（直指他版的链不动）
    // 失败回滚异步执行（同步 execSync rm -rf 2GB 级目录
    // 冻结 UI 数秒——违反"耗时操作必须异步"铁律）。回滚完成不阻塞
    // doneCb（用户已看到失败提示，回滚是后台清理）
    if (!success && DevEnvInstall.op !== null && DevEnvInstall.op.kind === 'install') {
      const prefix: string = DevEnvInstall.op.recipe.prefix;
      const base: string = prefix.substring(0, prefix.lastIndexOf('/'));
      const name: string = DevEnvInstall.op.name;
      const ver: string = DevEnvInstall.op.ver;
      // 异步执行全部回滚步骤（不阻塞回调链）。
      // current 目标三形态全覆盖：绝对 {prefix}、
      // 相对纯版本号 "{version}"（manifest to 写法）、绝对 */name/ver——只认
      // 绝对形态的话，相对 "5.3" 判定失败 → current 与 bin 链全残留。
      // bin 命令链同样两形态：经 current 跟随链（*/name/current/*）与直指版本
      // 目录的绝对链（*/name/ver/*，bash 的 from="{prefix}/bin/bash" 即此）。
      // 他版本在装时（current 指向别的 ver）guard 不中 → 误伤为零。
      // shell_rc 步骤已把本包的配方行并进托管块而包最终没装成：这些行没人用了，按卸载
      // 收尾的同一套逻辑摘掉。本版本没进账本，所以账本里若还有记录
      // 就是别的版本——它们的配方行共用，照旧保留。没登记在账本里的旧版本（磁盘上有它的
      // 版本目录）同样还在用这些行：只看账本会把它们的行摘掉
      if (DevEnvInstall.rcApplied && DevEnvRegistry.findAll(name).length === 0 &&
        DevEnvInstall.otherVersionsOnDisk(name, ver).length === 0) {
        const recipe: Recipe = DevEnvInstall.op.recipe;
        DevEnvUninstall.stripToolRc(name, RecipeParser.shellRcLines(name, ver, recipe),
          RecipeParser.sharedShellRcLines(name));
      }
      DevTask.shell(
        `rm -rf '${prefix}' 2>/dev/null; ` +
        `rmdir '${base}' 2>/dev/null; ` +
        `CURRENT='${base}/current'; TARGET=$(readlink "$CURRENT" 2>/dev/null); ` +
        `if [ "$TARGET" = "${prefix}" ] || [ "$TARGET" = "${ver}" ] || ` +
        `[[ "$TARGET" == */"${name}"/"${ver}" ]]; then ` +
        `rm -f "$CURRENT"; ` +
        `for L in ${HOME}/usr/local/bin/*; do T=$(readlink "$L" 2>/dev/null); ` +
        `[[ "$T" == */"${name}"/current/* || "$T" == */"${name}"/"${ver}"/* ]] && rm -f "$L"; done; fi; ` +
        `rm -f '${TMP_DIR}/${name}-${ver}.tar.gz' 2>/dev/null`,
        (_t: string, _e: boolean) => {},
        (_ok: boolean, _d: string) => {
          Logger.info('DevEnvInstall', 'rollback completed (async)');
        });
    }
    // 状态必须先清再回调：doneCb → TaskQueue.done → 下一任务 run() → install()
    // 会同步重设 op/cb（重入）——先回调后清会把下一任务的状态抹掉，
    // 下一任务所有步骤回调被 op===null 守卫吞掉 → 队列卡死（工具队列不前进）
    const cb = DevEnvInstall.doneCb;
    DevEnvInstall.op = null;
    DevEnvInstall.progressCb = null;
    DevEnvInstall.doneCb = null;
    if (cb !== null) {
      cb(success, message);
    }
  }

  private static P(key: string): string {
    // 当前步骤参数解析占位符
    const op = DevEnvInstall.op!;
    const step = op.recipe.steps[DevEnvInstall.stepIdx];
    const v: Object = step.params[key];
    if (typeof v === 'string') {
      return RecipeParser.resolve(v as string, op.name, op.ver, '', op.recipe.prefix);
    }
    return '';
  }

  // ─── action 分派 ─────────────────────────────────────────

  private static dispatch(step: StepSpec): void {
    switch (step.action) {
      case 'download':
        DevEnvInstall.actDownload();
        break;
      case 'verify_sha256':
        DevEnvInstall.actVerify();
        break;
      case 'normalize':
        DevEnvInstall.actNormalize();
        break;
      case 'extract':
        DevEnvInstall.actExtract();
        break;
      case 'chmod_bin':
        DevEnvInstall.actChmod();
        break;
      case 'symlink':
        DevEnvInstall.actSymlink();
        break;
      case 'link_bin':
        DevEnvInstall.actLinkBin();
        break;
      case 'ensurepip':
        DevEnvInstall.actEnsurepip();
        break;
      case 'shell_rc':
        DevEnvInstall.actShellRc();
        break;
      case 'exec_check':
        DevEnvInstall.actExecCheck();
        break;
      case 'provision':
        DevEnvInstall.actProvision();
        break;
      case 'shim':
        DevEnvInstall.actShim();
        break;
      case 'shebang_fix':
        DevEnvInstall.actShebangFix();
        break;
      case 'file_check':
        DevEnvInstall.actFileCheck();
        break;
      default:
        DevEnvInstall.stepFail(step, `未知 action「${step.action}」（manifest 协议违规）`);
    }
  }

  // download：url 来自条目级；dest 默认 {home}/tmp/{name}-{version}.tar.gz
  private static actDownload(): void {
    const op = DevEnvInstall.op!;
    // P2 磁盘预检：大包（2GB 级）装到解压步才失败太伤——下载前查工具链卷剩余
    // （需求≈压缩包+解压体 = size×2.5 保守；预检不过 fail fast 不浪费下载流量）
    try {
      const free: number = statfs.getFreeSizeSync(HOME);
      const need: number = (op.size > 0 ? op.size : 0) * 2.5 + 1048576 * 50;   // +50MB 系统余量
      if (op.size > 0 && free < need) {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(),
          `磁盘空间不足（剩余 ${(free / 1073741824).toFixed(1)}G，需约 ${(need / 1073741824).toFixed(1)}G——压缩包+解压体）`);
        return;
      }
    } catch (_) {
      // statfs 失败不阻断（探测性预检）
    }
    if (op.url === '') {
      DevEnvInstall.stepFail(DevEnvInstall.curStep(),
        '条目缺 url 字段（制品下载唯一取法 = url 直连）');
      return;
    }
    const tmpFile: string = DevEnvInstall.P('dest') !== ''
      ? DevEnvInstall.P('dest')
      : `${TMP_DIR}/${op.name}-${op.ver}.tar.gz`;
    // 缓存名掺 sha 前 8 位：制品重传（同版本号换内容）时缓存自动失效重新下载——
    // 否则缓存里留着旧的同名文件（下载任务见 DevDownload）+ verify 新 sha 比对
    // 旧文件必失败，且失败不清缓存源 → 同版本重装永远失败（用户抓到的真缺陷）
    const shaTag: string = op.sha256 !== '' ? `-${op.sha256.substring(0, 8)}` : '';
    const cacheName = `${op.name}-${op.ver}${shaTag}.tar.gz`;
    DevDownload.download(op.url, cacheName,
      (processed: number, _agentTotal: number, etaSec: number) => {
        const total: number = op.size > 0 ? op.size : _agentTotal;
        if (total > 0) {
          const pct: number = Math.min(100, Math.round(processed / total * 100));
          // P2 ETA：>20s 才显示（短下载不值得闪；大包 2GB 用户最关心）
          let eta: string = '';
          if (etaSec > 20) {
            const m: number = Math.floor(etaSec / 60);
            eta = m >= 1 ? ` 预计还需 ${m} 分 ${etaSec % 60} 秒` : ` 预计还需 ${etaSec} 秒`;
          }
          DevEnvInstall.report(
            `下载中 ${pct}% ${(processed / 1048576).toFixed(1)}M/${(total / 1048576).toFixed(0)}M${eta}`, pct);
        }
      },
      (ok: boolean, msg: string) => {
        if (DevEnvInstall.cancelled) { DevEnvInstall.finish(false, '已取消'); return; }
        if (!ok) { DevEnvInstall.stepFail(DevEnvInstall.curStep(), `下载失败：${msg}`); return; }
        DevTask.shell(
          `mkdir -p '${TMP_DIR}' && cp -f '${msg}' '${tmpFile}' && rm -f '${msg}' && echo DEVBOX_OK || echo DEVBOX_FAIL`,
          (_t: string, _e: boolean) => {
          }, (cpOk: boolean, _d: string) => {
            if (cpOk) { DevEnvInstall.stepDone(); } else { DevEnvInstall.stepFail(DevEnvInstall.curStep(), '文件落盘失败'); }
          });
      });
  }

  private static curStep(): StepSpec {
    // 取消后迟到回调（子进程被杀 code≠0→stepFail 参数求值先调 curStep）
    // → op 已 null → null 断言 crash。
    // 返回哑 step：stepFail 只取 id 做文案不 crash
    if (DevEnvInstall.op === null) {
      const stub: StepSpec = {
        id: 'cancelled', title: '已取消', action: '', weight: 1,
        optional: false, params: {} as Record<string, Object>
      };
      return stub;
    }
    return DevEnvInstall.op!.recipe.steps[DevEnvInstall.stepIdx];
  }

  /** request.agent saveas 缓存名（与 actDownload 一致；verify 失败清理用） */
  private static downloadCacheName(op: InstallOp): string {
    const shaTag: string = op.sha256 !== '' ? `-${op.sha256.substring(0, 8)}` : '';
    return `${op.name}-${op.ver}${shaTag}.tar.gz`;
  }

  // verify_sha256：比对条目级 sha256
  private static actVerify(): void {
    const op = DevEnvInstall.op!;
    const tmpFile: string = `${TMP_DIR}/${op.name}-${op.ver}.tar.gz`;
    let hashOut: string = '';
    DevEnvInstall.asyncHandle = execAsync(
      `sha256sum '${tmpFile}' 2>/dev/null | cut -d' ' -f1`,
      (t: string, _e: boolean) => { hashOut += t; },
      (code: number) => {
        DevEnvInstall.asyncHandle = null;
        const actual: string = hashOut.trim();
        if (code === 0 && actual === op.sha256) {
          DevEnvInstall.stepDone();
        } else {
          try { fs.unlinkSync(tmpFile); } catch (_) {
          }
          // 同步清理 cacheDir 源缓存（request.agent saveas——失败不清则这个坏文件一直
          // 留在缓存里）；op.url 为空的旧场景无 saveas 可清
          if (op.url !== '') {
            try {
              const ctx = AppStorage.get<common.UIAbilityContext>('ui_context_ctx');
              if (ctx !== undefined && ctx !== null) {
                const cachedName = DevEnvInstall.downloadCacheName(op);
                const stale = `${ctx.cacheDir}/${cachedName}`;
                if (fs.accessSync(stale)) { fs.unlinkSync(stale); }
              }
            } catch (_) {
            }
          }
          DevEnvInstall.stepFail(DevEnvInstall.curStep(),
            `SHA256 不匹配（期望 ${op.sha256.substring(0, 12)}…，实际 ${actual.substring(0, 12)}…）`);
        }
      },
    );
  }

  // normalize：dest 下唯一子目录上提到 dest
  private static actNormalize(): void {
    const dest: string = DevEnvInstall.P('dest') !== '' ? DevEnvInstall.P('dest') : DevEnvInstall.op!.recipe.prefix;
    DevEnvInstall.normalizeLayout(dest);
    DevEnvInstall.stepDone();
  }

  // extract：解压到 dest，随后自动 normalize（协议：extract 内含 normalize）
  private static actExtract(): void {
    const op = DevEnvInstall.op!;
    const tmpFile = `${TMP_DIR}/${op.name}-${op.ver}.tar.gz`;
    const dest: string = DevEnvInstall.P('dest') !== '' ? DevEnvInstall.P('dest') : op.recipe.prefix;
    const phase = (p: string): string => `[extract@${p}]`;   // 细粒度定位
    try {
      try {
        if (fs.accessSync(dest)) { execSync(`rm -rf '${dest}'`); }
      } catch (e) {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('rm旧目录')} ${e}`);
        return;
      }
      const parent = dest.substring(0, dest.lastIndexOf('/'));
      try {
        if (!fs.accessSync(parent)) { fs.mkdirSync(parent, true); }
      } catch (e) {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('mkdir父')} ${parent}: ${e}`);
        return;
      }
      try {
        fs.mkdirSync(dest, true);
      } catch (e) {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('mkdir')} ${dest}: ${e}`);
        return;
      }
      try {
        fs.accessSync(tmpFile);
      } catch (e) {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('包缺失')} ${tmpFile}`);
        return;
      }
      // 格式分发：写死 extractTarGz 的话，xz 制品（commandline-tools
      // 26.0.0.201 为 .tar.xz）被按 gzip 流解压 → rc=7 decompression stream error。
      // 用通用入口 'auto'（native 按 magic 识别 tar.gz/tar.xz/tar），对既有
      // gzip 制品行为不变
      NativeExtract.extract(tmpFile, dest, 'auto').then((code: number) => {
        try { fs.unlinkSync(tmpFile); } catch (_) {
        }
        if (code !== 0) { DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('native')} 解压失败 rc=${code}`); return; }
        setTimeout(() => {
          DevEnvInstall.normalizeLayout(dest);
          DevEnvInstall.stepDone();
        }, 50);
      }).catch((e: Object) => {
        DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('promise')} ${e}`);
      });
    } catch (e) {
      DevEnvInstall.stepFail(DevEnvInstall.curStep(), `${phase('外层')} ${e}`);
    }
  }

  /** 外壳目录上提 + usr/ 前缀上提（两种历史 tarball 布局兼容；协议 A1 兜底） */
  private static normalizeLayout(destDir: string): void {
    try {
      const entries = fs.listFileSync(destDir);
      if (entries.length === 1) {
        const only = entries[0];
        const onlyPath = `${destDir}/${only}`;
        if (fs.statSync(onlyPath).isDirectory()) {
          // 协议语义（SPEC 2.2）：外壳上提=把 <dest>/<外壳>/* 移入 <dest>，缺省
          // 自动探测单根目录——无内容前置条件。原 hasBin/hasUsr/hasLib 防御是
          // python 型布局的历史兜底，挡住了 commandline-tools 型多组件根
          // （顶层 hvigor/ohpm/node/sdk 无 bin|usr|lib → 上提被跳过 →
          // {version}/command-line-tools/hvigor/... 多一层外壳，manifest 声明
          // {prefix}/hvigor/... 落空，linkbin 报源不存在）
          const subEntries = fs.listFileSync(onlyPath);
          for (const se of subEntries) {
            try { fs.renameSync(`${onlyPath}/${se}`, `${destDir}/${se}`); } catch (_) {
            }
          }
          try { fs.rmdirSync(onlyPath); } catch (_) {
          }
        }
      }
      const usrPath = `${destDir}/usr`;
      try {
        if (fs.accessSync(usrPath)) {
          const usrEntries = fs.listFileSync(usrPath);
          for (const ue of usrEntries) {
            try { fs.renameSync(`${usrPath}/${ue}`, `${destDir}/${ue}`); } catch (_) {
            }
          }
          try { fs.rmdirSync(usrPath); } catch (_) {
          }
        }
      } catch (_) {
      }
    } catch (_) {
    }
  }

  // chmod_bin：目录内实体加执行位（fs 无 chmod，shell 实现）
  private static actChmod(): void {
    const dir: string = DevEnvInstall.P('dir') !== '' ? DevEnvInstall.P('dir') : `${DevEnvInstall.op!.recipe.prefix}/bin`;
    try {
      execSync(`find '${dir}' -type f -exec chmod +x {} + 2>/dev/null; echo OK`) ?? '';
    } catch (_) {
    }
    DevEnvInstall.stepDone();
  }

  /** 读符号链接的指向（fs 无 readLink，走 shell；命令尾带回显的退出码）。
   *  execSync 不抛异常也不带退出码，命令执行器起不来时只返回一段错误文本——没有退出码标记
   *  就不能把返回值当成链接指向，否则恢复原指向时会把这段文本写成链接目标。
   *  @returns 指向文本；'' = 该路径不是符号链接或不存在；null = 命令没能执行，结论未知 */
  static readLink(linkPath: string): string | null {
    const out: string = execSync(`readlink '${linkPath}' 2>/dev/null; echo " rc=$?"`) ?? '';
    const idx: number = out.lastIndexOf(' rc=');
    if (idx < 0) { return null; }
    return out.substring(idx + 4).trim() === '0' ? out.substring(0, idx).trim() : '';
  }

  /** 建链后回读校验不过时的收尾：把链接恢复成建链前的样子，返回链接最终状态的说明（写进回执）。
   *  prev = 建链前的指向（readLink 的返回：'' = 建链前没有链接；null = 未能探明）。
   *  要摘的是上一步刚建出的符号链接：用 fs.unlinkSync——只摘链接本身，摘不掉会抛。
   *  不走 shell rm -rf：execSync 不带退出码，删没删掉无从得知，随后的建链报"已存在"会被
   *  误读成"链接不存在" */
  static restoreLink(linkPath: string, target: string, prev: string | null): string {
    if (prev === target) { return '原指向与新指向相同，链接未改动'; }
    let gone: string = '新链接已摘除';
    try {
      fs.unlinkSync(linkPath);
    } catch (_) {
      // 摘除报错不等于链接还在：路径已经不在时同样报错——探明之后再下结论。
      // 探明本身也有三种结果：还在 / 确认不在 / 没能探明（权限、IO 报错时链接可能还在，
      // 不能当成"不在"）
      const present: boolean | null = DevEnvInstall.linkPresent(linkPath);
      if (present === true) { return '摘除新链接失败，新链接仍在'; }
      if (present === null) { return '摘除新链接报错，链接当前状态未能探明'; }
      gone = '新链接已不在';
    }
    if (prev === null) { return `建链前的指向未能探明，${gone}`; }
    if (prev === '') { return `建链前没有链接，${gone}`; }
    try {
      fs.symlinkSync(prev, linkPath);
    } catch (_) {
      // 原指向写不回去：至少把新写入的指向放回去，不留一个没有 current 链接的安装目录
      try {
        fs.symlinkSync(target, linkPath);
      } catch (_) {
        // 两次都没建出来：按说链接已经不在——确认之后再写进回执
        const left: boolean | null = DevEnvInstall.linkPresent(linkPath);
        return left === false ? '恢复原指向失败，链接不存在'
          : left === true ? '恢复原指向失败，链接仍在但指向未知' : '恢复原指向失败，链接状态未知';
      }
      // 新指向放回去了要回读核对：建链调用没抛错不等于链接就指向它
      const back: string | null = DevEnvInstall.readLink(linkPath);
      if (back === target) { return '恢复原指向失败，链接仍指向新写入的指向'; }
      if (back === null) { return '恢复原指向失败，新指向已写入但回读未能核对'; }
      return back === '' ? '恢复原指向失败，新指向写入后回读为空（该路径不是符号链接或不存在）'
        : `恢复原指向失败，新指向写入后回读不符（${back}）`;
    }
    return DevEnvInstall.readLink(linkPath) === prev ? '已恢复原指向' : '已写回原指向，但回读未能核对';
  }

  /** 路径上有没有东西：true = 有；false = 确认没有（ENOENT 13900002）；null = 没能探明。
   *  只有 ENOENT 能证明"不在"——权限、IO 等其他报错时路径可能还在，不能当成"不在" */
  static linkPresent(path: string): boolean | null {
    try {
      fs.lstatSync(path);
      return true;
    } catch (e) {
      let code: number = 0;
      try {
        code = (e as BusinessError).code;
      } catch (_) {
        code = 0;
      }
      return code === 13900002 ? false : null;
    }
  }

  /** 建链调用没建出链接（symlinkSync 抛错）时的收尾。调用前旧链接已经被清掉：按建链前的指向放回去，
   *  否则原本可用的旧版本失去 current 链接——安装报失败并回滚之后，这个链接也不会自己回来。
   *  与 restoreLink 不同：此时没有"刚建出的新链接"可摘，只管把原指向放回去。
   *  prev = 建链前的指向（readLink 的返回：'' = 建链前没有链接；null = 未能探明） */
  static restoreMissingLink(linkPath: string, prev: string | null): string {
    const present: boolean | null = DevEnvInstall.linkPresent(linkPath);
    const state: string = present === true ? '该路径上仍有文件' : present === null ? '链接当前状态未能探明' : '链接当前不存在';
    if (prev === null) { return `建链前的指向未能探明，${state}`; }
    if (prev === '') { return `建链前没有链接，${state}`; }
    // 没确认路径是空的就不往上建：建链调用自己会报"已存在"，结论交给回读
    if (present !== false) { return `恢复原指向未进行（${state}）`; }
    try {
      fs.symlinkSync(prev, linkPath);
    } catch (_) {
      return `恢复原指向失败，${state}`;
    }
    return DevEnvInstall.readLink(linkPath) === prev ? '已恢复原指向' : '已写回原指向，但回读未能核对';
  }

  // symlink：link/to/relative/condition(always|if_no_valid)
  private static actSymlink(): void {
    const op = DevEnvInstall.op!;
    const step = DevEnvInstall.curStep();
    const linkPath: string = DevEnvInstall.P('link');
    let target: string = DevEnvInstall.P('to');
    const relative: boolean = step.params['relative'] !== false;   // 默认相对
    const condition: string = (step.params['condition'] as string) ?? 'always';
    if (linkPath === '' || target === '') {
      DevEnvInstall.stepFail(step, 'symlink 缺 params.link/to（协议违规）');
      return;
    }
    // relative=false：链接目标存绝对路径 = 版本目录 + to（to 相对版本目录）。to 里带 {prefix} 占位符时
    // P() 已把它展开成绝对路径，再拼一次版本目录就是"版本目录/版本目录/…"的坏链
    if (!relative && !target.startsWith('/')) {
      target = `${op.recipe.prefix}/${target}`;
    }
    // if_no_valid：链接有效（存在且目标可达）则跳过——首版设活跃语义
    if (condition === 'if_no_valid') {
      try {
        fs.lstatSync(linkPath);
        fs.statSync(linkPath);   // 悬空会抛
        DevEnvInstall.report('（已有有效链接，跳过）');
        DevEnvInstall.stepDone(true);
        return;
      } catch (_) {
      }
    }
    // 清旧（含悬空/实体目录残留）→ 建链。建链前记下原指向：回读校验不过时据此把链接恢复原样
    const prev: string | null = DevEnvInstall.readLink(linkPath);
    try {
      fs.lstatSync(linkPath);
      execSync(`rm -rf '${linkPath}' 2>/dev/null`);
    } catch (_) {
    }
    try {
      fs.symlinkSync(target, linkPath);
    } catch (e) {
      // 建链没建出来：上面的 rm -rf 已经把旧链接清掉了——先把原指向放回去再报失败，
      // 否则失败回滚之后原本可用的旧版本也失去了 current 链接
      const restored: string = DevEnvInstall.restoreMissingLink(linkPath, prev);
      DevEnvInstall.stepFail(step, `建链失败 ${linkPath} → ${target}：${e}；${restored}`);
      return;
    }
    // 校验回读（fs 无 readLink，shell）
    const back: string | null = DevEnvInstall.readLink(linkPath);
    if (back !== target) {
      // 校验不过——回读不符，或回读没能进行（没有证据说链接不对，同样不能报成功）。这一步判失败之后，
      // 失败回滚会删掉本次安装的版本目录：链接若还指着它就成了悬空链接，原本活跃的旧版本也跟着失效。
      // 所以两种情况都先把链接恢复成建链前的样子，再按实际情况报告
      const restored: string = DevEnvInstall.restoreLink(linkPath, target, prev);
      DevEnvInstall.stepFail(step, back === null ? `链接校验未能进行（命令执行器未给出结果；${restored}）`
        : `链接校验不符（${restored}）：${back === '' ? '回读为空（该路径不是符号链接或不存在）' : back}`);
      return;
    }
    // 建出来的是"本包安装目录/current"且指向本次安装的版本 → 活跃版本就是它（首版设活跃；已有的有效
    // 链接在上面跳过了，不会走到这里）。装完登记快照时据此同步记下活跃版本。判定不能只看路径以
    // /current 结尾：否则别的包的 current 链接、或指向别的版本的链接，也会把本次安装记成活跃
    const prefix: string = op.recipe.prefix;
    const pkgDir: string = prefix.substring(0, prefix.lastIndexOf('/'));
    let seg: string = target;
    while (seg.endsWith('/')) { seg = seg.substring(0, seg.length - 1); }
    seg = seg.substring(seg.lastIndexOf('/') + 1);
    if (linkPath === `${pkgDir}/current` && seg === op.ver) {
      DevEnvInstall.activated = true;
    }
    DevEnvInstall.stepDone();
  }

  // link_bin：links 数组逐对建链（from 为相对文本原样写入）
  private static actLinkBin(): void {
    const step = DevEnvInstall.curStep();
    const links: Object[] = (step.params['links'] as Object[]) ?? [];
    if (links.length === 0) {
      DevEnvInstall.stepFail(step, 'link_bin 缺 params.links（协议违规）');
      return;
    }
    for (let i = 0; i < links.length; i++) {
      const pair: Record<string, Object> = links[i] as Record<string, Object>;
      const fromRaw: string = (pair['from'] as string) ?? '';
      const toRaw: string = (pair['to'] as string) ?? '';
      const from: string = RecipeParser.resolve(fromRaw, DevEnvInstall.op!.name, DevEnvInstall.op!.ver, '', DevEnvInstall.op!.recipe.prefix);
      const to: string = RecipeParser.resolve(toRaw, DevEnvInstall.op!.name, DevEnvInstall.op!.ver, '', DevEnvInstall.op!.recipe.prefix);
      if (from === '' || to === '') {
        DevEnvInstall.stepFail(step, `links[${i}] 缺 from/to`);
        return;
      }
      const parent = to.substring(0, to.lastIndexOf('/'));
      try {
        if (!fs.accessSync(parent)) { fs.mkdirSync(parent, true); }
      } catch (_) {
      }
      // 1) to 已存在且不悬空 → 保留（旧活跃版本的链有效；多版本共存 install 不抢链，
      //    切换由 activate 配方重建——probe 走 current 会在异版本系追加时错位）
      let keep = false;
      try {
        fs.statSync(to);   // 悬空会抛（lstat 存在但 stat 不可达）
        keep = true;
      } catch (_) {
      }
      if (keep) { continue; }
      // 2) probe 探测本次 prefix：验证「声明的实体在本制品有效」。
      //    - from 为相对 dir 的链文本（../pkg/current/bin/x）→ 与 parent 拼 + current 段
      //      替换为本次版本目录（探测瞬态 current 会在异版本系活跃时误判）
      //    - from 为绝对路径（{prefix}/bin/x，协议 6cdf8a36 起平台新形态）→ 原样探测，
      //      不可与 parent 拼接（拼出废路径必 fail，报「链接源不存在」）
      const op = DevEnvInstall.op!;
      const joined: string = from.startsWith('/') ? from : `${parent}/${from}`;
      const probePath: string = joined
        .replace(`/${op.name}/current/`, `/${op.name}/${op.ver}/`);
      try {
        const probe: string = execSync(`test -e '${probePath}' && echo OK || echo MISSING`) ?? '';
        if (probe.indexOf('MISSING') >= 0) {
          DevEnvInstall.stepFail(step, `链接源不存在：${from}（制品/前置步骤未提供，协议违例）`);
          return;
        }
      } catch (_) {
      }
      // 3) 清旧（含悬空）→ 建链
      try {
        try { fs.lstatSync(to); fs.unlinkSync(to); } catch (_) {
        }
        fs.symlinkSync(from, to);
      } catch (e) {
        DevEnvInstall.stepFail(step, `建链失败 ${to}：${e}`);
        return;
      }
    }
    DevEnvInstall.stepDone();
  }

  // ensurepip：bin（版本化实体）-m ensurepip --upgrade
  private static actEnsurepip(): void {
    const step = DevEnvInstall.curStep();
    const bin: string = DevEnvInstall.P('bin');
    if (bin === '') {
      DevEnvInstall.stepFail(step, 'ensurepip 缺 params.bin');
      return;
    }
    // 异步执行（解 wheel 数十秒，execSync 会冻结 UI——耗时操作必须异步铁律）
    DevEnvInstall.report('正在引导 pip（ensurepip，可能需要一分钟）…');
    DevEnvInstall.asyncHandle = execAsync(
      `'${bin}' -m ensurepip --upgrade 2>&1 | tail -2`,
      (_t: string, _e: boolean) => {
      },
      (code: number) => {
        DevEnvInstall.asyncHandle = null;
        if (code === 0) {
          DevEnvInstall.stepDone();
        } else {
          DevEnvInstall.stepFail(DevEnvInstall.curStep(), `ensurepip 失败（exit ${code}）`);
        }
      },
    );
  }

  // shell_rc：file/block_id/lines —— 标记块写入（幂等）。目标是 DevBox 托管块（线上配方
  // 用的都是 ohpcd devenv）时为**合并**：新行并入、块内其余行与 brew eval 行保留；其他
  // block_id 才是整块替换。语义与块定位规则见 DevEnvPaths.replaceMarkedBlock
  private static actShellRc(): void {
    const step = DevEnvInstall.curStep();
    const file: string = DevEnvInstall.P('file') !== '' ? DevEnvInstall.P('file') : `${HOME}/.zshrc`;
    const blockId: string = (step.params['block_id'] as string) ?? '';
    if (blockId === '') {
      DevEnvInstall.stepFail(step, 'shell_rc 缺 params.block_id（协议违规）');
      return;
    }
    // parse 已在入口拒掉畸形 lines；这里再拦一道（防御：执行器可能拿到别处构造的步骤）——
    // 字符串会被逐字符拆成多行写进文件，对象会落成一行 "[object Object]"
    const linesRaw: Object = step.params['lines'] ?? [];
    if (!RecipeParser.isStringArray(linesRaw)) {
      DevEnvInstall.stepFail(step, 'shell_rc 的 lines 不是字符串数组（协议违规）');
      return;
    }
    const linesArr: Object[] = linesRaw as Object[];
    const lines: string[] = [];
    for (const l of linesArr) {
      lines.push(RecipeParser.resolve(`${l}`, DevEnvInstall.op!.name, DevEnvInstall.op!.ver, '', DevEnvInstall.op!.recipe.prefix));
    }
    // 读文件、合并块、写回放在同一段写锁里：另一个进程（环境变量页保存、MCP 开关、卸载收尾）
    // 不会夹在"读"和"写"之间改这个文件。返回空串 = 写成功
    const err: string | null = DevEnvPaths.withLock<string>((): string => DevEnvInstall.actShellRcLocked(file, blockId, lines));
    if (err !== null && err === '') {
      // 回滚只摘 ~/.zshrc 托管块里的行；配方写的是别的文件 / 别的块时不置位（否则回滚会
      // 对托管块做一次无谓的按段重写）
      if (DevEnvPaths.isManagedBlockId(blockId) && file === `${HOME}/.zshrc`) {
        DevEnvInstall.rcApplied = true;
      }
      DevEnvInstall.stepDone();
      return;
    }
    DevEnvInstall.stepFail(step, err ?? `写入 ${file} 失败：文件正在被其他操作修改（${blockId} 块）`);
  }

  /** actShellRc 在写锁里执行的部分：返回空串 = 写成功，否则是失败原因 */
  private static actShellRcLocked(file: string, blockId: string, lines: string[]): string {
    // 严格读：目标文件在却读不出（IO 错误/权限）时不能按空文件继续——下面的写入会把
    // 整份文件替换成只有这一个块（目标默认是 ~/.zshrc）。与 DevEnvPaths 的写块路径
    // 同一套落盘语义：先备份、临时文件 + rename、写满为止
    const content: string | null = DevEnvPaths.readTextStrict(file);
    if (content === null) {
      return `读取 ${file} 失败，未写入（${blockId} 块）`;
    }
    // 块定位/原位替换/缺结束标记的处理见 DevEnvPaths.replaceMarkedBlock
    const out: string = DevEnvPaths.replaceMarkedBlock(content, blockId, lines);
    try {
      DevEnvPaths.backupFile(file);
      if (!DevEnvPaths.writeFile(file, out)) {
        return `写入 ${file} 失败（${blockId} 块）`;
      }
      return '';
    } catch (e) {
      return `写入 ${file} 失败：${e}`;
    }
  }

  // exec_check：cmd（绝对路径/实体名）+ expect_stdout_prefix
  private static actExecCheck(): void {
    const step = DevEnvInstall.curStep();
    let cmd: string = DevEnvInstall.P('cmd');
    if (cmd === '') {
      DevEnvInstall.stepFail(step, 'exec_check 缺 params.cmd');
      return;
    }
    // install 阶段 current 段=本次版本目录（与 link_bin probe 同构语义）：
    // if_no_valid 下安装不抢活跃，cmd 写 current/bin/python{major_minor} 在
    // 多版本共存时指向旧版目录必然 not found（如 3.12.15 活跃装 3.13.16）
    const op0 = DevEnvInstall.op!;
    cmd = cmd.replace(`/${op0.name}/current/`, `/${op0.name}/${op0.ver}/`);
    const expectPrefix: string = (step.params['expect_stdout_prefix'] as string) ?? '';
    const expectRcRaw: Object | undefined = step.params['expect_rc'];
    try {
      if (expectRcRaw !== undefined && expectRcRaw !== null) {
        // expect_rc 形态（如 node 配方）：一条命令串取真实退出码+首行输出
        const tmpOut = `${TMP_DIR}/exec_check.out`;
        const out: string = execSync(
          `${cmd} > '${tmpOut}' 2>&1; rc=$?; head -1 '${tmpOut}'; echo __RC=$rc; rm -f '${tmpOut}'`) ?? '';
        const rcMark: string = out.substring(out.lastIndexOf('__RC=') + 5).trim();
        const firstLine: string = out.substring(0, out.lastIndexOf('__RC=')).trim();
        const expectRc: number = Number(`${expectRcRaw}`) || 0;
        if (rcMark !== `${expectRc}`) {
          DevEnvInstall.stepFail(step,
            `验证不符：期望退出码 ${expectRc}，实际 ${rcMark}（${firstLine.substring(0, 30)}）`);
          return;
        }
        DevEnvInstall.report(firstLine.substring(0, 36));
        DevEnvInstall.stepDone();
        return;
      }
      const out: string = execSync(`${cmd} 2>&1 | head -1`) ?? '';
      if (expectPrefix !== '') {
        const resolved: string = RecipeParser.resolve(expectPrefix,
          DevEnvInstall.op!.name, DevEnvInstall.op!.ver, '', DevEnvInstall.op!.recipe.prefix);
        if (!out.startsWith(resolved)) {
          DevEnvInstall.stepFail(step, `验证不符：期望「${resolved}…」，实际「${out.substring(0, 30)}」`);
          return;
        }
      } else if (out.trim() === '') {
        DevEnvInstall.stepFail(step, '验证无输出');
        return;
      }
      DevEnvInstall.report(out.trim().substring(0, 36));
      DevEnvInstall.stepDone();
    } catch (e) {
      DevEnvInstall.stepFail(step, `执行失败：${e}`);
    }
  }

  // file_check（协议 v2 第 16 词）：文件系统级探测，不 exec
  // 命令本体——沙箱天然免疫（应用环境≠用户环境，协议只验部署完整性）。
  // expect 三档：exists（存在）/ executable（存在+执行位）/ elf（存在+ELF 魔数）
  // 铁律：path 用 {prefix} 本次产物、禁 current（同 exec_check——多版本共存时
  // current 指旧版目录）；缺文件 fail loud（expat 型"manifest 声明 bin 包里没有"
  // 前置暴露）；elf 档拦截"声明二进制实为脚本"的打包错误
  private static actFileCheck(): void {
    const step = DevEnvInstall.curStep();
    const op = DevEnvInstall.op!;
    const pathTpl: string = DevEnvInstall.P('path');
    const expect: string = (step.params['expect'] as string) ?? 'executable';
    if (pathTpl === '') {
      DevEnvInstall.stepFail(step, 'file_check 缺 params.path');
      return;
    }
    if (expect !== 'exists' && expect !== 'executable' && expect !== 'elf') {
      DevEnvInstall.stepFail(step, `file_check expect 非法「${expect}」（词表：exists/executable/elf）`);
      return;
    }
    // 占位符解析 + current 段替换为本次版本目录（铁律：禁 current）
    let path: string = RecipeParser.resolve(pathTpl, op.name, op.ver, '', op.recipe.prefix);
    path = path.replace(`/${op.name}/current/`, `/${op.name}/${op.ver}/`);
    if (path.includes(`/${op.name}/current/`)) {
      DevEnvInstall.stepFail(step, `file_check path 禁用 current（铁律同 exec_check）`);
      return;
    }
    try {
      // 一条探测命令出三档判定（shell 分支 + od 取魔数——execSync 无返回码形态，
      // 输出编码判定与全链既有风格一致）
      const verdict: string = (execSync(
        `if [ ! -e '${path}' ]; then echo NOT_EXISTS; ` +
        `elif [ ! -x '${path}' ]; then echo NOT_EXEC; ` +
        `elif [ "$(head -c 4 '${path}' 2>/dev/null | od -An -tx1 | tr -d ' \\n')" = "7f454c46" ]; then echo ELF; ` +
        `else echo SCRIPT; fi`) ?? '').trim();
      if (verdict === 'NOT_EXISTS') {
        DevEnvInstall.stepFail(step, `产物缺失：${path}（manifest 声明与制品不符，请核查制品布局）`);
        return;
      }
      if (expect === 'exists') {
        DevEnvInstall.report(`${path} 存在`);
        DevEnvInstall.stepDone();
        return;
      }
      if (verdict === 'NOT_EXEC') {
        DevEnvInstall.stepFail(step, `无执行位：${path}（expect=executable）`);
        return;
      }
      if (expect === 'executable') {
        DevEnvInstall.report(`${path} 可执行`);
        DevEnvInstall.stepDone();
        return;
      }
      // expect === 'elf'
      if (verdict === 'ELF') {
        DevEnvInstall.report(`${path} ELF`);
        DevEnvInstall.stepDone();
      } else {
        DevEnvInstall.stepFail(step, `非 ELF（${verdict === 'SCRIPT' ? '脚本文本' : '未知格式'}）：${path}（manifest 声明二进制，制品实为其他形态）`);
      }
    } catch (e) {
      DevEnvInstall.stepFail(step, `探测失败：${e}`);
    }
  }

  // shim：dir + entries[{name, exec}] —— 写命令包装脚本（协议化 npm/npx/corepack 包装）
  // exec 形如 "node lib/node_modules/npm/bin/npm-cli.js"：node 固定用 {prefix 所在 current}/bin/node，
  // 相对路径基于 current 目录
  private static actShim(): void {
    const step = DevEnvInstall.curStep();
    const dir: string = DevEnvInstall.P('dir');
    const entries: Object[] = (step.params['entries'] as Object[]) ?? [];
    if (dir === '' || entries.length === 0) {
      DevEnvInstall.stepFail(step, 'shim 缺 params.dir/entries');
      return;
    }
    // current 路径：prefix=…/<name>/<version> → …/<name>/current
    const prefix: string = DevEnvInstall.op!.recipe.prefix;
    const base: string = prefix.substring(0, prefix.lastIndexOf('/'));
    const currentDir: string = `${base}/current`;
    const nodeBin: string = `${currentDir}/bin/node`;
    try {
      if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
    } catch (_) {
    }
    for (let i = 0; i < entries.length; i++) {
      const ent: Record<string, Object> = entries[i] as Record<string, Object>;
      const name: string = (ent['name'] as string) ?? '';
      const execRaw: string = (ent['exec'] as string) ?? '';
      if (name === '' || execRaw === '') {
        DevEnvInstall.stepFail(step, `entries[${i}] 缺 name/exec`);
        return;
      }
      // exec 首 token 是解释器（node），其余为相对 current 的脚本路径
      const toks: string[] = execRaw.trim().split(/\s+/);
      const scriptRel: string = toks.length > 1 ? toks.slice(1).join(' ') : '';
      if (scriptRel === '') {
        DevEnvInstall.stepFail(step, `entries[${i}] exec 缺脚本路径：${execRaw}`);
        return;
      }
      const scriptPath = `${dir}/${name}`;
      const content = `#!/system/bin/sh\nexec "${nodeBin}" "${currentDir}/${scriptRel}" "$@"\n`;
      try { fs.lstatSync(scriptPath); fs.unlinkSync(scriptPath); } catch (_) {
      }
      try {
        const f = fs.openSync(scriptPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
        fs.writeSync(f.fd, content);
        fs.closeSync(f.fd);
        execSync(`chmod +x '${scriptPath}'`);   // fs 无 chmod
      } catch (e) {
        DevEnvInstall.stepFail(step, `shim ${name} 写入失败：${e}`);
        return;
      }
    }
    DevEnvInstall.stepDone();
  }

  // shebang_fix：dir + pattern + replace —— 扫描脚本首行（shebang），匹配则替换为 "#!{replace}"
  // （用例：perl 包把 "#!.*perl" 统一改为 "#!{prefix}/bin/perl-wrapper"）
  private static actShebangFix(): void {
    const step = DevEnvInstall.curStep();
    const op = DevEnvInstall.op!;
    const dirRaw: string = (step.params['dir'] as string) ?? 'bin';
    const pattern: string = (step.params['pattern'] as string) ?? '';
    const replaceTpl: string = (step.params['replace'] as string) ?? '';
    if (pattern === '' || replaceTpl === '') {
      DevEnvInstall.stepFail(step, 'shebang_fix 缺 params.pattern/replace');
      return;
    }
    const dir: string = dirRaw.startsWith('/')
      ? RecipeParser.resolve(dirRaw, op.name, op.ver, '', op.recipe.prefix)
      : `${op.recipe.prefix}/${dirRaw}`;
    const replace: string = RecipeParser.resolve(replaceTpl, op.name, op.ver, '', op.recipe.prefix);
    const re = new RegExp(pattern);
    let files: string[] = [];
    try {
      files = fs.listFileSync(dir);
    } catch (e) {
      DevEnvInstall.stepFail(step, `shebang_fix 目录不可读 ${dir}：${e}`);
      return;
    }
    let fixed = 0;
    const decoder = util.TextDecoder.create('utf-8', { fatal: false });
    for (const f of files) {
      const path = `${dir}/${f}`;
      try {
        if (fs.statSync(path).isDirectory()) { continue; }
        // 读前 512B 判首行（避免整读大文件）
        const fh = fs.openSync(path, fs.OpenMode.READ_ONLY);
        const buf = new ArrayBuffer(512);
        fs.readSync(fh.fd, buf);
        fs.closeSync(fh.fd);
        const head: string = decoder.decodeToString(new Uint8Array(buf));
        const nl = head.indexOf('\n');
        const firstLine: string = nl >= 0 ? head.substring(0, nl) : head;
        if (!re.test(firstLine)) { continue; }
        // 匹配 → 整文件重写首行
        const text: string = fs.readTextSync(path);
        const nl2 = text.indexOf('\n');
        const rest: string = nl2 >= 0 ? text.substring(nl2 + 1) : '';
        const wf = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
        fs.writeSync(wf.fd, `#!${replace}\n${rest}`);
        fs.closeSync(wf.fd);
        fixed++;
      } catch (_) {
        // 单文件失败继续（不阻断）
      }
    }
    DevEnvInstall.report(`修正 ${fixed} 个脚本 shebang`);
    DevEnvInstall.stepDone();
  }

  // provision：tool=pip/npm/maven —— 装后首配源（用户无配置才写，不覆盖）
  private static actProvision(): void {
    const tool: string = (DevEnvInstall.curStep().params['tool'] as string) ?? '';
    const cfg = DiscoveryService.latest();
    try {
      if (tool === 'pip') {
        const idx: string = cfg.recommendedPipIndex();
        const conf: string = `${HOME}/.pip/pip.conf`;
        if (idx !== '' && !fs.accessSync(conf)) {
          try {
            if (!fs.accessSync(`${HOME}/.pip`)) { fs.mkdirSync(`${HOME}/.pip`, true); }
          } catch (_) {
          }
          const f = fs.openSync(conf, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
          fs.writeSync(f.fd, `[global]\nindex-url = ${idx}\n`);
          fs.closeSync(f.fd);
        }
      } else if (tool === 'npm') {
        // 配方参数驱动（平台 6cdf8a36 形态）：prefix（全局位置——npm 推断机制在
        // 软链/多版本环境不可靠，显式指 current 随切换重指）+ registry（镜像源）
        const prefix: string = DevEnvInstall.P('prefix');
        const regRaw: string = DevEnvInstall.P('registry');
        const reg: string = regRaw !== '' ? regRaw : cfg.recommendedNpmRegistry();
        const rcPath: string = `${HOME}/.npmrc`;
        let text: string = '';
        try { text = fs.readTextSync(rcPath); } catch (_) {
        }
        // 逐项"缺才写"（用户已有配置不覆盖——provision 语义；两项独立检查）
        const lines: string[] = text === '' ? [] : text.split('\n');
        let hasPrefix = false;
        let hasReg = false;
        for (const line of lines) {
          const t: string = line.trim();
          if (t.startsWith('prefix=')) { hasPrefix = true; }
          if (t.startsWith('registry=')) { hasReg = true; }
        }
        let changed = false;
        if (prefix !== '' && !hasPrefix) { lines.push(`prefix=${prefix}`); changed = true; }
        if (reg !== '' && !hasReg) { lines.push(`registry=${reg}`); changed = true; }
        if (changed) {
          try {
            const f = fs.openSync(rcPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
            fs.writeSync(f.fd, lines.join('\n') + '\n');
            fs.closeSync(f.fd);
          } catch (_) {
          }
        }
      } else if (tool === 'maven') {
        const reg: string = cfg.mavenRegistry;
        const settings: string = `${HOME}/.m2/settings.xml`;
        if (reg !== '' && !fs.accessSync(settings)) {
          try {
            if (!fs.accessSync(`${HOME}/.m2`)) { fs.mkdirSync(`${HOME}/.m2`, true); }
          } catch (_) {
          }
          const f = fs.openSync(settings, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
          fs.writeSync(f.fd, `<settings><mirrors><mirror><id>ohpcd</id><mirrorOf>central</mirrorOf><url>${reg}</url></mirror></mirrors></settings>`);
          fs.closeSync(f.fd);
        }
      }
    } catch (_) {
    }
    DevEnvInstall.stepDone();
  }
}

// ─── 切换（activate 配方驱动） ─────────────────────────────

export class DevEnvSwitch {

  static switch(name: string, ver: string, spec: ActivateSpec | null,
    onProgress: ProgressCallback, onDone: DoneCallback): void {
    if (spec === null || spec.steps.length === 0) {
      onDone(false, 'manifest 未提供 activate 配方');
      return;
    }
    const prefix: string = `${HOME}/usr/local/${name}/${ver}`;
    const steps: StepSpec[] = spec.steps;
    const run = (i: number): void => {
      if (i >= steps.length) {
        onProgress({ step: steps.length, totalSteps: steps.length, text: '完成', percent: 100 });
        onDone(true, `已切换 ${name} → ${ver}`);
        return;
      }
      const s: StepSpec = steps[i];
      onProgress({ step: i + 1, totalSteps: steps.length, text: `${s.title}…`, percent: Math.round(i / steps.length * 100) });
      // activate 只含元数据级操作（symlink/link_bin）；逐个内联执行（与安装执行器同语义）
      const r = DevEnvSwitch.runOne(s, name, ver, prefix);
      if (r === '') { run(i + 1); } else { onDone(false, `[${s.id}] ${r}`); }
    };
    run(0);
  }

  /** 单步执行，返回空=成功，否则错误信息（仅支持元数据级 action） */
  private static runOne(s: StepSpec, name: string, ver: string, prefix: string): string {
    const res = (tpl: string): string => RecipeParser.resolve(tpl, name, ver, '', prefix);
    try {
      if (s.action === 'symlink') {
        const linkPath: string = res((s.params['link'] as string) ?? '');
        let target: string = res((s.params['to'] as string) ?? '');
        const relative: boolean = s.params['relative'] !== false;
        if (linkPath === '' || target === '') {
          return 'symlink 缺 params.link/to（协议违规）';
        }
        // relative=false：to 里带占位符时 res() 已展开成绝对路径，再拼版本目录就是
        // "版本目录/版本目录/…"的坏链（与安装执行器 actSymlink 同一守卫）
        if (!relative && !target.startsWith('/')) { target = `${prefix}/${target}`; }
        const condition: string = (s.params['condition'] as string) ?? 'always';
        if (condition === 'if_no_valid') {
          try { fs.lstatSync(linkPath); fs.statSync(linkPath); return ''; } catch (_) {
          }
        }
        // 建链前记下原指向：回读校验不过时据此把链接恢复原样
        const prev: string | null = DevEnvInstall.readLink(linkPath);
        try { fs.lstatSync(linkPath); execSync(`rm -rf '${linkPath}' 2>/dev/null`); } catch (_) {
        }
        try {
          fs.symlinkSync(target, linkPath);
        } catch (e) {
          // 建链没建出来：上面的 rm -rf 已经把旧链接清掉了——先把原指向放回去再报失败
          return `建链失败 ${linkPath} → ${target}：${e}；${DevEnvInstall.restoreMissingLink(linkPath, prev)}`;
        }
        // 校验回读（与安装执行器同一套）：链接写歪了，切换不能报成功
        const back: string | null = DevEnvInstall.readLink(linkPath);
        if (back === target) { return ''; }
        if (back === null) {
          // 命令执行器没能执行回读：没有证据说链接不对，不动它；但也不能报成功
          return '链接校验未能进行（命令执行器未给出结果），链接已写入';
        }
        // 链接已写入但校验不过：把磁盘恢复成建链前的样子——账本与活跃版本都只在切换成功时更新，
        // 留着新指向就成了"报失败、实际已切换"
        return `链接校验不符（${DevEnvInstall.restoreLink(linkPath, target, prev)}）：${back === '' ? '回读为空（该路径不是符号链接或不存在）' : back}`;
      }
      if (s.action === 'link_bin') {
        const links: Object[] = (s.params['links'] as Object[]) ?? [];
        for (let i = 0; i < links.length; i++) {
          const pair: Record<string, Object> = links[i] as Record<string, Object>;
          const from: string = res((pair['from'] as string) ?? '');
          const to: string = res((pair['to'] as string) ?? '');
          const parent = to.substring(0, to.lastIndexOf('/'));
          try {
            if (!fs.accessSync(parent)) { fs.mkdirSync(parent, true); }
          } catch (_) {
          }
          try { fs.lstatSync(to); fs.unlinkSync(to); } catch (_) {
          }
          fs.symlinkSync(from, to);
        }
        return '';
      }
      if (s.action === 'shim') {
        const dir: string = res((s.params['dir'] as string) ?? '');
        const entries: Object[] = (s.params['entries'] as Object[]) ?? [];
        const currentDir: string = `${HOME}/usr/local/${name}/current`;
        const nodeBin: string = `${currentDir}/bin/node`;
        try {
          if (!fs.accessSync(dir)) { fs.mkdirSync(dir, true); }
        } catch (_) {
        }
        for (let i = 0; i < entries.length; i++) {
          const ent: Record<string, Object> = entries[i] as Record<string, Object>;
          const nm: string = (ent['name'] as string) ?? '';
          const execRaw: string = (ent['exec'] as string) ?? '';
          const toks: string[] = execRaw.trim().split(/\s+/);
          const scriptRel: string = toks.length > 1 ? toks.slice(1).join(' ') : '';
          if (nm === '' || scriptRel === '') { return `shim entries[${i}] 不合规`; }
          const scriptPath = `${dir}/${nm}`;
          try { fs.lstatSync(scriptPath); fs.unlinkSync(scriptPath); } catch (_) {
          }
          try {
            const f = fs.openSync(scriptPath, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
            fs.writeSync(f.fd, `#!/system/bin/sh\nexec "${nodeBin}" "${currentDir}/${scriptRel}" "$@"\n`);
            fs.closeSync(f.fd);
            execSync(`chmod +x '${scriptPath}'`);
          } catch (e) {
            return `shim ${nm} 写入失败：${e}`;
          }
        }
        return '';
      }
      if (s.action === 'shell_rc') {
        // activate 一般不需要（块已由 install 写入且版本无关）；实现同安装执行器语义
        const file: string = res((s.params['file'] as string) ?? `${HOME}/.zshrc`);
        const blockId: string = (s.params['block_id'] as string) ?? '';
        const linesRaw: Object = s.params['lines'] ?? [];
        // lines 不是字符串数组（配方畸形）时不写：字符串会被逐字符拆成多行（同安装执行器的拦截）
        if (!RecipeParser.isStringArray(linesRaw)) {
          return `shell_rc 的 lines 不是字符串数组`;
        }
        const linesArr: Object[] = linesRaw as Object[];
        return DevEnvSwitch.writeBlock(file, blockId, linesArr.map((l): string => res(`${l}`)));
      }
      return `activate 不支持 action「${s.action}」（协议违规）`;
    } catch (e) {
      return `${e}`;
    }
  }

  private static writeBlock(file: string, blockId: string, lines: string[]): string {
    if (blockId === '') { return 'shell_rc 缺 block_id'; }
    // 读文件、合并块、写回放在同一段写锁里（语义同安装执行器的 actShellRc）
    const err: string | null = DevEnvPaths.withLock<string>((): string => DevEnvSwitch.writeBlockLocked(file, blockId, lines));
    return err ?? '文件正在被其他操作修改，未写入';
  }

  private static writeBlockLocked(file: string, blockId: string, lines: string[]): string {
    // 严格读 + 备份 + 临时文件写（语义同安装执行器的 actShellRc）
    const content: string | null = DevEnvPaths.readTextStrict(file);
    if (content === null) { return `读取 ${file} 失败，未写入`; }
    try {
      DevEnvPaths.backupFile(file);
      return DevEnvPaths.writeFile(file, DevEnvPaths.replaceMarkedBlock(content, blockId, lines))
        ? '' : `写入 ${file} 失败`;
    } catch (e) {
      return `写入失败：${e}`;
    }
  }
}

// ─── 卸载（uninstall 配方驱动） ───────────────────────────

export class DevEnvUninstall {

  static uninstall(op: UninstallOp, onProgress: ProgressCallback, onDone: DoneCallback): void {
    if (op.spec.steps.length === 0) {
      onDone(false, 'manifest 未提供 uninstall 配方');
      return;
    }
    const steps: StepSpec[] = op.spec.steps;
    const run = (i: number): void => {
      if (i >= steps.length) {
        DevEnvUninstall.afterRemove(op, onProgress, onDone);
        return;
      }
      const s: StepSpec = steps[i];
      onProgress({ step: i + 1, totalSteps: steps.length + 1, text: `${s.title}…`, percent: -1 });
      if (s.action === 'remove_dir') {
        const tpl: string = (s.params['target'] as string) ?? '{prefix}';
        const target: string = RecipeParser.resolve(tpl, op.name, op.ver, '', `${HOME}/usr/local/${op.name}/${op.ver}`);
        DevEnvUninstall.rmAsync(target, (ok: boolean, err: string) => {
          if (!ok && !s.optional) { onDone(false, `[${s.id}] 删除失败 ${err}`); return; }
          run(i + 1);
        });
      } else {
        onDone(false, `[${s.id}] uninstall 不支持 action「${s.action}」（协议违规）`);
      }
    };
    run(0);
  }

  /** 卸后联动：auto_activate=highest_remaining / on_last_removed=clear_current_and_block */
  private static afterRemove(op: UninstallOp, onProgress: ProgressCallback, onDone: DoneCallback): void {
    const base = `${HOME}/usr/local/${op.name}`;
    if (op.remaining.length === 0) {
      // 配方行与 PATH 目录段分开记结果。合成一个布尔时，"写失败 / 读不出"会同时带出"PATH 配置
      // 未能同步清理"和"环境行未摘（PATH 目录段已摘）"两句互相矛盾的话
      let linesOk: boolean = true;    // 配方行摘除（没有要摘的 / 因共有关系判不全而没摘，不计入）
      let pathOk: boolean = true;     // PATH 目录段摘除
      // 其他已装工具的配方查不全时（op.rc.shared === null）配方行一行不摘——如实带在回执里，
      // 否则值型行（JAVA_HOME、SSL_CERT_DIR…）会无声地留在文件里指向已删除的目录
      let sharedUnknown: boolean = false;
      if (op.spec.onLastRemoved === 'clear_current_and_block') {
        try { execSync(`rm -rf '${base}/current' 2>/dev/null`); } catch (_) {
        }
        // 块没清理成（读不出/写失败）时如实带在回执里——目录已删而 PATH 配置还在
        sharedUnknown = op.rc.shared === null;
        if (op.rc.shared !== null) {
          linesOk = DevEnvPaths.stripRecipeLines(op.rc.lines, op.rc.shared);
        }
        pathOk = DevEnvPaths.stripPathLine(op.name);
      } else {
        // 配方没写 on_last_removed：托管块按配方不动；版本目录删掉之后 current 若还指着它，
        // 它就是一条悬空链接（经 current 的命令链接全都跟着失效）——只去掉这一条悬空链接
        DevEnvUninstall.dropDanglingCurrent(op.name, op.ver);
      }
      // 全局 bin 目录里经 current 指向该工具的命令链接此时都已悬空（current 已清）。清完再
      // 回执：清不干净时悬空链接还在，回执里要说
      DevEnvUninstall.sweepBinLinks(op.name, op.ver, true, (sweepOk: boolean): void => {
        const sweepNote: string = DevEnvUninstall.sweepNote(sweepOk);
        // 安装记录没删成（账本读不出 / 写失败）要带进回执：目录与链接已清而账本还留着记录，
        // 工具会一直显示为已安装——不能静默
        const delOk: boolean = DevEnvRegistry.del(op.name, op.ver);
        // 快照失效：账本已删而 installedCache 残留旧版本，随后的 install
        // 会误判 already installed（MCP 卸载→安装连击）
        EnvStore.invalidateInstalled(op.name);
        // 版本目录与 current 都已不在：工具目录空了就一并删掉，不留空壳——空壳目录会被
        // 目录探测当成"已安装"（MCP uninstall_tool 再次调用时走目录清理分支）。
        // rmdir 只删空目录：用户放在这个目录里的东西不会被删，非空就原样留着
        try { execSync(`rmdir '${base}' 2>/dev/null`); } catch (_) {
        }
        // ~/.zshrc 收尾结果的回执附注：读不出时只说一句（说不出是哪一类行没摘成）
        let rcNote: string = '';
        if (!linesOk || !pathOk) {
          if (!DevEnvPaths.zshrcReadable()) {
            rcNote = '；~/.zshrc 读取失败，本工具的环境行可能残留，请手动检查';
          } else if (!linesOk && pathOk) {
            rcNote = '；~/.zshrc 里本工具的环境行未能摘除（PATH 目录段已摘），可在环境变量页检查';
          } else if (linesOk && !pathOk) {
            rcNote = '；PATH 配置未能同步清理，可在环境变量页检查';
          } else {
            rcNote = '；~/.zshrc 未能更新，本工具的环境行与 PATH 目录段可能残留，请手动检查';
          }
        }
        const sharedNote: string = sharedUnknown
          ? `；其他已装工具的安装配方查不全，~/.zshrc 里本工具的环境行未摘${pathOk ? '（PATH 目录段已摘）' : ''}，可在环境变量页检查`
          : '';
        const ownNote: string = !op.rc.ownUnknown ? ''
          : op.orphan ? '；该版本不在制品目录里，它写入 ~/.zshrc 的环境行可能未摘，可在环境变量页检查'
          : '；本工具有版本的安装配方无法解析，它写入 ~/.zshrc 的环境行可能未摘，可在环境变量页检查';
        onDone(true, `${op.name} ${op.ver} 已卸载${op.orphan ? '（该版本不在制品目录里，已按目录清理）' : ''}（无剩余版本）` +
          rcNote + sharedNote + ownNote + sweepNote + DevEnvUninstall.delNote(delOk));
      });
      return;
    }
    // 卸掉的不是最后一个版本：经 current 的命令链接仍指向剩下的版本（有效，不动），
    // 只有直指被删版本目录的链接悬空。清完再接着做后面的切换和回执（清不干净时回执里要说）
    DevEnvUninstall.sweepBinLinks(op.name, op.ver, false, (sweepOk: boolean): void => {
      const sweepNote: string = DevEnvUninstall.sweepNote(sweepOk);
      if (op.spec.autoActivate === 'highest_remaining') {
        // 语义化版本降序（数字段逐位比）——原字典序 9.9 会压过 9.10
        const sorted: string[] = op.remaining.slice().sort((a: string, b: string): number => DevEnvInstall.verCmpDesc(a, b));
        const top: string = sorted[0];
        const spec: ActivateSpec | null = op.activateOf(top);
        // relinkOnly：剩余最高版本查不到激活配方，只是把 current 重新接过去——没有执行任何
        // 激活步骤，回执不能说"活跃已切至"
        const finish = (ok: boolean, msg: string, relinkOnly: boolean): void => {
          const delOk: boolean = DevEnvRegistry.del(op.name, op.ver);
          // 快照同步去掉被卸的版本（不能只靠异步纠正）：紧接着卸下一个版本时 remaining 必须准确
          if (ok) { EnvStore.removeInstalled(op.name, op.ver, top); }
          else { EnvStore.invalidateInstalled(op.name, op.remaining); }   // 剩余版本照旧算已装，等纠正补活跃
          const delNote: string = DevEnvUninstall.delNote(delOk);
          if (!ok) {
            onDone(false, `已卸载但切换失败：${msg}${delNote}${sweepNote}`);
            return;
          }
          // 剩余最高版本就是卸前的活跃版本 → 活跃没变；否则一律切到剩余最高版本（卸掉的是活跃
          // 版本，或卸前活跃版本不是剩余里最高的，或卸前没有活跃版本）——回执如实说。
          // 孤儿版本与末版卸载同样带上"已按目录清理"的说明
          const orphanNote: string = op.orphan ? '（该版本不在制品目录里，已按目录清理）' : '';
          const same: boolean = op.activeBefore === top;
          onDone(true, relinkOnly
            ? `${op.name} ${op.ver} 已卸载${orphanNote}，current 已重新指向 ${top}（manifest 未提供 ${top} 的 activate 配方，未执行激活步骤）${delNote}${sweepNote}`
            : `${op.name} ${op.ver} 已卸载${orphanNote}，${same ? `活跃版本仍为 ${top}` : `活跃已切至 ${top}`}${delNote}${sweepNote}`);
        };
        if (spec === null) {
          // 剩余最高版本不在制品目录里（查不到激活配方）：兜底只把 current 重新指过去，
          // 不让它悬空指向刚删掉的版本
          const relinked: boolean = DevEnvUninstall.relinkCurrent(op.name, top);
          finish(relinked, relinked ? '' : 'manifest 未提供 activate 配方，且 current 重连失败', true);
          return;
        }
        DevEnvSwitch.switch(op.name, top, spec, onProgress, (ok: boolean, msg: string) => {
          let note: string = msg;
          if (!ok && !DevEnvUninstall.currentValid(op.name)) {
            // 切换中途失败且 current 仍指向已删版本：至少把 current 接回剩余版本
            note += DevEnvUninstall.relinkCurrent(op.name, top) ? `；current 已重连至 ${top}` : '；current 仍指向已删除的版本，请在语言环境页重新切换';
          }
          finish(ok, note, false);
        });
        return;
      }
      const delOk: boolean = DevEnvRegistry.del(op.name, op.ver);
      EnvStore.invalidateInstalled(op.name, op.remaining);
      onDone(true, `${op.name} ${op.ver} 已卸载` + sweepNote + DevEnvUninstall.delNote(delOk));
    });
  }

  /** 安装记录删除失败的回执附注（删成了 = 空串）。原因与指引取自 DevEnvRegistry.del 刚记下的
   *  失败原因：账本读不出 / 账本写不成各有一句能照做的话——只说"安装记录未能删除，本工具
   *  可能仍显示为已安装"的话，没说为什么、该怎么办 */
  private static delNote(delOk: boolean): string {
    return delOk ? '' : `；${DevEnvRegistry.delFailNote()}`;
  }

  /** 卸载 / 回滚收尾——安装时合并进托管块的逆操作：摘掉本工具配方写入的行与它在 PATH 行里的
   *  目录段。先按原文摘配方行、后按段摘 PATH：含非 DevBox 段的配方 PATH 行（rust 的
   *  .cargo/bin、commandline-tools 的各子目录）只有在原文形态下才能逐字对上，先走段重写会
   *  改掉它的文本，之后就摘不掉了。
   *  shared = 其他仍装着的包的配方也会写的行（不摘）；null = 共有关系判不全，配方行一行不摘
   *  （PATH 目录段照摘）。
   *  @returns 块清理是否完成（无需改动也算；读不出/写失败 → false，文件未动） */
  static stripToolRc(name: string, lines: string[], shared: string[] | null): boolean {
    let ok: boolean = true;
    if (shared !== null) {
      ok = DevEnvPaths.stripRecipeLines(lines, shared);
    }
    return DevEnvPaths.stripPathLine(name) && ok;
  }

  /** 清掉全局 bin 目录（~/usr/local/bin）里指向被卸载版本、已悬空的命令链接，以及引用
   *  current 的包装脚本（版本切换生成的 npm / npx / corepack——普通文件，readlink 看不出来）。
   *  经 current 的跟随链只在 last 时才清（current 已不存在）；还有别的版本时它们指向剩下的
   *  版本，必须保留。ver 传空串 = 指向该工具任意版本的链接都清（目录整体删除的场合）。
   *  目标路径限定在本工具的目录内（绝对 /storage/…/usr/local/<名>/<版本>/… 或
   *  相对 ../<名>/<版本>/…），用户链到别处的同名副本不动。异步执行，清完（或者有一条删不掉时）经 onDone 回报：调用方据此决定回执里要不要带一句"命令链接未能全部清理" */
  private static sweepBinLinks(name: string, ver: string, last: boolean, onDone: (ok: boolean) => void): void {
    const direct: string = ver === ''
      ? `"$T" == "${HOME}/usr/local/${name}/"* || "$T" == "../${name}/"*`
      : `"$T" == "${HOME}/usr/local/${name}/${ver}/"* || "$T" == "../${name}/${ver}/"*`;
    const viaCurrent: string = last
      ? ` || "$T" == "${HOME}/usr/local/${name}/current/"* || "$T" == "../${name}/current/"*` : '';
    // 包装脚本按完整模板认：两行、首行是 #!/system/bin/sh、第二行以 exec "<current>/" 开头
    // （只按"内容里出现 current 路径"认会误删用户自己写的、恰好提到这个路径的脚本）
    const shim: string = last
      ? `elif [ -f "$L" ] && [ "$(head -1 "$L" 2>/dev/null)" = "#!/system/bin/sh" ] && ` +
        `head -2 "$L" 2>/dev/null | tail -1 | grep -q '^exec "/storage/Users/currentUser/usr/local/${name}/current/'; ` +
        `then rm -f "$L" || R=1; `
      : '';
    // R 记下有没有哪一条链接删不掉：循环不会中途停，最后以它作为退出码
    DevTask.shell(
      `R=0; for L in ${HOME}/usr/local/bin/*; do if [ -L "$L" ]; then T=$(readlink "$L" 2>/dev/null); ` +
      `if [[ ${direct}${viaCurrent} ]]; then rm -f "$L" || R=1; fi; ${shim}fi; done; exit $R`,
      (_t: string, _e: boolean) => {},
      (ok: boolean, _d: string) => { onDone(ok); });
  }

  /** 命令链接清理结果的回执附注（清干净了 = 空串） */
  private static sweepNote(ok: boolean): string {
    return ok ? '' : '；~/usr/local/bin 里指向该工具的命令链接未能全部清理，请手动检查';
  }

  /** current 指向刚被删掉的版本时去掉这条链接（指向别的版本、或者是实体目录时不动）。
   *  卸载配方没写 on_last_removed 的场合用：版本目录删掉之后，这样的 current 是悬空链接 */
  private static dropDanglingCurrent(name: string, ver: string): void {
    const link: string = `${HOME}/usr/local/${name}/current`;
    try {
      const target: string = (execSync(`readlink '${link}' 2>/dev/null`) ?? '').trim();
      if (target === ver || target === `${HOME}/usr/local/${name}/${ver}`) {
        fs.unlinkSync(link);
      }
    } catch (_) {
    }
  }

  /** 目录整体删除（旧版直接解压安装的遗留，不在账本里）之后清命令链接：指向该工具目录的
   *  链接与引用 current 的包装脚本都清 */
  static sweepToolLinks(name: string): void {
    DevEnvUninstall.sweepBinLinks(name, '', true, (_ok: boolean): void => {
    });
  }

  /** 同 sweepToolLinks，清完把结果交给调用方：没有清干净时 note 是一句附注（以「；」开头），
   *  清干净了是空串——回执里如实带上 */
  static sweepToolLinksNote(name: string, onDone: (note: string) => void): void {
    DevEnvUninstall.sweepBinLinks(name, '', true, (ok: boolean): void => {
      onDone(DevEnvUninstall.sweepNote(ok));
    });
  }

  /** current 链接是否指向一个存在的目录（悬空 = 否；没有链接 = 否） */
  static currentValid(name: string): boolean {
    try {
      fs.statSync(`${HOME}/usr/local/${name}/current`);
      return true;
    } catch (_) {
      return false;
    }
  }

  /** 把 current 重新指向某个版本（相对链接，同协议 symlink 步骤的写法）。
   *  剩余最高版本在制品目录里查不到激活配方、或切换中途失败时的兜底：经 current 的命令
   *  链接与包装脚本引用的都是 current 路径，重连之后随之恢复有效 */
  private static relinkCurrent(name: string, top: string): boolean {
    const linkPath: string = `${HOME}/usr/local/${name}/current`;
    try { fs.lstatSync(linkPath); fs.unlinkSync(linkPath); } catch (_) {
    }
    try {
      fs.symlinkSync(top, linkPath);
      return true;
    } catch (_) {
      return false;
    }
  }

  /** 异步递归删除（子进程执行，主线程零占用；输出带诊断探针——rm exit + 落盘验证） */
  private static rmAsync(dir: string, onDone: (ok: boolean, err: string) => void): void {
    try {
      const lines: string[] = [];
      DevTask.shell(
        `rm -rf '${dir}' 2>&1; echo "EXIT=$?"; ls -d '${dir}' 2>/dev/null || echo GONE`,
        (t: string, _e: boolean) => { lines.push(t.trim()); },
        (_ok: boolean, _d: string) => {
          const out: string = lines.join('|');
          const gone: boolean = out.indexOf('GONE') >= 0;
          onDone(gone, gone ? '' : `rm诊断[${out.substring(0, 60)}]`);
        },
      );
    } catch (e) {
      onDone(false, `${e}`);
    }
  }
}
