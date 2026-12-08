/**
 * DevEnvRegistry —— 本地安装账本（devenvPkgRegistry put/del）
 *
 * 协议对齐：PolarisTerm DEVENV-SPEC §8（GUI 任务协议 → 本地安装账本）
 * 装/卸成功落账 manifest 快照——离网可见/卸载有据
 * 多个应用（DevBox、DevPython 等）共用同一账本文件：每个「包名 + 版本」一条记录，带安装方和
 * 安装时间。安装方只作记录——版本列表、切换、卸载都不按它区分，别的应用装的版本在 DevBox 里
 * 同样可以查看、切换和卸载（卸载前有确认）。切换版本不改账本：账本记的是「装了哪些版本」，
 * 当前生效的版本只由安装目录下的 current 链接表达
 */

import fs from '@ohos.file.fs';
import { BusinessError } from '@kit.BasicServicesKit';
import { DevEnvPaths } from './DevEnvPaths';

const HOME = '/storage/Users/currentUser';
const REGISTRY_PATH = `${HOME}/usr/local/.devbox/devenv-pkg-registry.json`;

export interface PkgRecord {
  name: string;           // 'python' | 'git' | ...
  ver: string;            // '3.12.15'
  installedBy: string;    // 安装方：'DevBox' 或其他应用的名称（如 'DevPython'），只作记录
  installedAt: string;    // 安装时间（ISO 时间）
  manifestSnapshot: Record<string, Object>;  // manifest 条目快照（离网可见；DevBox 2.0.1 起含
                                               // 安装 / 激活 / 卸载配方的原文，见 EnvStore.fromSnapshot）
}

export class DevEnvRegistry {

  /** 一条记录成立的最小条件：是对象、name / ver 都是字符串。读取路径跳过不成立的元素，
   *  写路径遇到不成立的元素整体拒写（见 loadForWrite） */
  private static valid(r: PkgRecord): boolean {
    return r !== null && r !== undefined
      && typeof r.name === 'string' && typeof r.ver === 'string';
  }

  /** 读取全部记录（fs 直读——原 execSync cat 在账本增长后受命令长度/转义
   *  影响，读坏返回 [] 曾连锁清空全部记录：rust 回滚 del 读坏 → write([])）。
   *  records 不是数组、或数组里有畸形元素（null、缺字段的对象）时：不是数组 → 没有记录；
   *  畸形元素跳过。对非数组（如 "records": {...}）调用 filter 会直接抛 TypeError，
   *  在异步回调里没有调用方能接住 */
  /** 安装账本的文件路径（界面进程盯梢它的修改时间用） */
  static path(): string {
    return REGISTRY_PATH;
  }

  static all(): PkgRecord[] {
    try {
      const raw: string = fs.readTextSync(REGISTRY_PATH);
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const records: Object = parsed['records'];
      if (!Array.isArray(records)) { return []; }
      return (records as PkgRecord[]).filter((r: PkgRecord) => DevEnvRegistry.valid(r));
    } catch (_) {
      return [];
    }
  }

  /** 查找指定包的记录 */
  static find(name: string, ver: string): PkgRecord | null {
    const records = DevEnvRegistry.all();
    for (const r of records) {
      if (r.name === name && r.ver === ver) {
        return r;
      }
    }
    return null;
  }

  /** 查找指定包的所有版本记录 */
  static findAll(name: string): PkgRecord[] {
    const records = DevEnvRegistry.all();
    return records.filter(r => r.name === name);
  }

  /** 写路径专用读取（put / del 的底稿）：文件不存在或没有内容 = 空账本；
   *  文件在却读不出（IO 错误 / 权限）、或内容不是合法账本（JSON 解析失败 / records 不是数组）
   *  = null，调用方必须放弃本次写入。读取路径（all）遇到同样的文件只能回答"没有记录"；
   *  写路径若也照此理解，下一条 put / del 就会拿一条新记录（或空表）顶掉整本账——
   *  账本里其余几十条安装记录全没了 */
  private static loadForWrite(): PkgRecord[] | null {
    let raw: string = '';
    try {
      raw = fs.readTextSync(REGISTRY_PATH);
    } catch (e) {
      return (e as BusinessError).code === 13900002 ? [] : null;
    }
    if (raw.trim() === '') { return []; }
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const records: Object = parsed['records'];
      if (!Array.isArray(records)) { return null; }
      // 数组里有畸形元素（null、缺字段的对象）：不知道它原本是哪条安装记录，同样按"读不出"
      // 处理——原样放行的话，put / del 里读它的 name 时抛 TypeError，调用方拿到的是一句
      // 裸的 "Cannot read property…" 而不是账本读不出的说明
      const list: PkgRecord[] = records as PkgRecord[];
      for (let i = 0; i < list.length; i++) {
        if (!DevEnvRegistry.valid(list[i])) { return null; }
      }
      return list;
    } catch (_) {
      return null;
    }
  }

  /** 账本能不能读：文件不存在、没有内容算能读（空账本）；文件在却读不出或内容不合法算不能读。
   *  all() 在这两种情况下都只能回答"没有记录"——需要区分的调用方（卸载收尾判断哪些行被
   *  别的工具共用）先问这里 */
  static readable(): boolean {
    return DevEnvRegistry.loadForWrite() !== null;
  }

  /** 账本在却读不出时的失败原因（put 抛出的异常文本，会出现在安装回执里） */
  private static readonly READ_FAILED: string =
    `安装账本读取失败：${REGISTRY_PATH}（文件存在但读不出或内容不是合法账本；为避免覆盖其余安装记录，本次没有写入）`;

  /** 装成功落账（put）。已有同一「包名 + 版本」的记录时（上次装过、修复安装，或另一个应用
   *  登记的）只更新清单快照，安装方和安装时间沿用原记录的——改写以后，是哪个应用、什么时候
   *  装上的就查不回来了 */
  static put(name: string, ver: string, manifestSnapshot: Record<string, Object>): void {
    const loaded = DevEnvRegistry.loadForWrite();
    if (loaded === null) {
      throw new Error(DevEnvRegistry.READ_FAILED);
    }
    const records: PkgRecord[] = loaded;
    // 已有同包同版本 → 只换清单快照
    const existing = records.findIndex(r => r.name === name && r.ver === ver);
    const rec: PkgRecord = {
      name: name,
      ver: ver,
      installedBy: 'DevBox',
      installedAt: new Date().toISOString(),
      manifestSnapshot: manifestSnapshot,
    };
    if (existing >= 0) {
      const old: PkgRecord = records[existing];
      // 原记录的安装方 / 安装时间缺失或是空白（不完整的旧记录）时才用本次的
      if (typeof old.installedBy === 'string' && old.installedBy.trim() !== '') {
        rec.installedBy = old.installedBy;
      }
      if (typeof old.installedAt === 'string' && old.installedAt.trim() !== '') {
        rec.installedAt = old.installedAt;
      }
      records[existing] = rec;
    } else {
      records.push(rec);
    }
    // 写盘失败要抛出来：调用方据此按"已安装但登记失败"回报，而不是把没登记上的安装当成功。
    // 带上失败原因：建目录失败 / 账本文件写不满各是什么错，只说"写入失败"
    // 时无从下手
    if (!DevEnvRegistry.write(records)) {
      throw new Error(`安装账本写入失败：${REGISTRY_PATH}${DevEnvRegistry.writeFailNote()}`);
    }
  }

  /** 卸载成功删账（del）。ver 传空串 = 删该包全部版本的记录（空串若只当成"版本号为空串
   *  的记录"，一条也删不掉——通用工具页卸载就删不掉安装记录）。
   *  @returns 该包名下已没有要删的记录（本来就没有 / 已删）为 true；账本读不出或写失败为
   *  false——调用方据此在回执里说明"安装记录未删，可能仍显示为已安装"，不能静默 */
  static del(name: string, ver: string): boolean {
    DevEnvRegistry.delFailReason = '';   // 每次重新记：上一次失败的原因不带进这一次
    const loaded = DevEnvRegistry.loadForWrite();
    if (loaded === null) {
      // 读不出就什么都不写（写 = 拿空表顶掉整本账）；要删的那条此刻本就读不到
      console.error(`[DevEnvRegistry] del skipped, registry unreadable: ${name} ${ver}`);
      DevEnvRegistry.delFailReason = '安装记录未能删除（安装账本读取失败），本工具可能仍显示为已安装；'
        + '请检查该账本文件是否可读、内容是否完整，修复后再卸载一次即可补删安装记录';
      return false;
    }
    const records: PkgRecord[] = loaded;
    const filtered = records.filter(r => !(r.name === name && (ver === '' || r.ver === ver)));
    if (filtered.length === records.length) { return true; }   // 没有可删的记录：不白写一次账本
    if (!DevEnvRegistry.write(filtered)) {
      console.error(`[DevEnvRegistry] del failed: ${name} ${ver}`);
      // 失败原因一并带上：账本目录建不出来（位置被同名文件占着 / 没有权限）
      // 时"请检查磁盘空间"会把人引向错的方向——原因说的是什么，就照着它查
      DevEnvRegistry.delFailReason = `安装记录未能删除，本工具可能仍显示为已安装（${DevEnvRegistry.writeFailReason}）；`
        + '请检查磁盘空间与安装账本目录是否可写，之后重新卸载一次即可补删安装记录';
      return false;
    }
    return true;
  }

  /** 最近一次 del 失败的原因与指引（del 成功 = 空串）。卸载回执据此说明安装记录为什么没删掉、
   *  该怎么办——不能只说"安装记录未能删除" */
  private static delFailReason: string = '';

  static delFailNote(): string {
    return DevEnvRegistry.delFailReason;
  }

  /** 最近一次 write 没写成的原因（写成了 = 空串）。put / del 的回执据此带出原因：
   *  建账本目录失败时是 ensureDir 抛出的那句话，账本文件写不满 / 读回不一致时是 writeFileExact
   *  那一类——只回"安装账本写入失败：<路径>"的话，原因就只有控制台日志里有 */
  private static writeFailReason: string = '';

  private static writeFailNote(): string {
    const r: string = DevEnvRegistry.writeFailReason;
    return r === '' ? '' : `（${r}）`;
  }

  /** 落盘。写盘失败返回 false（调用方据此得知写入失败——只打一行日志的话，调用方无从得知）。
   *  写法与环境变量文件同一个：临时文件写满、读回逐字一致才改名顶替原账本——写到一半
   *  失败（磁盘满 / IO 错误）时原账本原封不动，不会被截成空文件或半截 JSON */
  private static write(records: PkgRecord[]): boolean {
    const json = JSON.stringify({ records: records }, null, 2);
    DevEnvRegistry.writeFailReason = '';
    try {
      DevEnvRegistry.ensureDir();
      if (!DevEnvPaths.writeFileExact(REGISTRY_PATH, json)) {
        console.error(`[DevEnvRegistry] write failed: ${REGISTRY_PATH}`);
        DevEnvRegistry.writeFailReason = '账本文件没有写完，已有的安装记录未改动';
        return false;
      }
      return true;
    } catch (e) {
      console.error(`[DevEnvRegistry] write failed: ${e}`);
      DevEnvRegistry.writeFailReason = e instanceof Error ? e.message : `${e}`;
      return false;
    }
  }

  /** 账本目录不在就建出来（同步）。不能用 fs.mkdir(dir, true)：这个两参重载返回 Promise，
   *  目录是异步建的、没人等它——目录本来就在时无感（写文件不依赖这一次 mkdir），全新安装的
   *  第一笔落账却会在目录还没建出来时打开临时文件：ENOENT → "安装账本写入失败"，目录随后才
   *  出现（空的）。把账本目录挪开 → 经 MCP 装 cflow → 已安装但登记失败 */
  static ensureDir(): void {
    const dir: string = `${HOME}/usr/local/.devbox`;
    if (DevEnvRegistry.isDir(dir)) { return; }
    // 位置被一个普通文件占着：不能再建目录，后面往里写账本也一定失败——说清楚是哪一个文件
    // 挡了路（只按"路径存在"放行的话，回执里就只有一句"写入失败"）
    let occupied: boolean = false;
    try {
      occupied = fs.accessSync(dir);
    } catch (_) {
      occupied = false;
    }
    if (occupied) {
      throw new Error(`创建账本目录失败：${dir} 被同名文件占用，请移走该文件`);
    }
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 主进程与托盘进程同时首装会撞上"已存在"：目录在了就算到位
      if (!DevEnvRegistry.isDir(dir)) {
        const msg: string = (e as BusinessError).message;
        throw new Error(`创建账本目录失败：${dir}，${msg}`);
      }
    }
  }

  /** 路径存在且是目录（statSync 读不出 / 抛错一律按"不是目录"处理，由调用方决定怎么办） */
  private static isDir(path: string): boolean {
    try {
      return fs.statSync(path).isDirectory();
    } catch (_) {
      return false;
    }
  }
}
