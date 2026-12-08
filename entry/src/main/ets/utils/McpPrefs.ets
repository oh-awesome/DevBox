/**
 * McpPrefs — MCP Server 开关持久化
 *
 * 记录用户上次的 MCP 服务开关状态：
 * - 写入方：TrayAbility（实际执行启停的进程，单一写入源）
 * - 读取方：EntryAbility 启动时水化 AppStorage（UI 指示灯）；
 *           TrayAbility 启动时决定是否拉起 MCP Server
 *
 * 默认值：false（首次安装不自动启动——本地网络服务应由用户主动开启；
 * 未写入过开关的新装/清数据设备读到 false，EntryAbility 也就不拉托盘）
 */
import dataPreferences from '@ohos.data.preferences';
import fs from '@ohos.file.fs';
import { common } from '@kit.AbilityKit';
import { DevEnvPaths } from './DevEnvPaths';

const PREF_FILE = 'devbox_prefs';
const KEY_MCP_ENABLED = 'mcp_enabled';

export class McpPrefs {

  static async getMcpEnabled(ctx: common.Context): Promise<boolean> {
    try {
      const pref = await dataPreferences.getPreferences(ctx, PREF_FILE);
      const v = await pref.get(KEY_MCP_ENABLED, false);
      return v === true || v === 'true';
    } catch (_) {
      return false;
    }
  }

  static async setMcpEnabled(ctx: common.Context, enabled: boolean): Promise<void> {
    try {
      const pref = await dataPreferences.getPreferences(ctx, PREF_FILE);
      await pref.put(KEY_MCP_ENABLED, enabled);
      await pref.flush();
    } catch (_) {
    }
  }
}

/** brew PATH 优先（brew 页勾选项 / MCP brew_priority）：写入方 brew 页与 MCP 开关，
 *  读取方 EntryAbility / TrayAbility 启动水化 → DevEnvPaths.brewPathPriority，以及 MCP
 *  派发安装 / 卸载 / 切换任务之前（这些任务在托盘进程里重写 .zshrc 托管块，按这个位给
 *  brew eval 行落位）。
 *
 *  存储是应用沙箱 files 目录下的标记文件（内容 "1" / "0"），两个进程共用同一份；每次都从
 *  磁盘读、同步返回。不用 data.preferences：preferences 实例按进程缓存（同一进程
 *  再调 getPreferences 拿到的还是启动时加载的那份，不会重读磁盘），页面所在进程写入后，
 *  托盘进程"重新读取"得到的仍是自己启动时的旧值——UI 拨过开关，经 MCP 派发的任务照样
 *  按旧值落位。
 *  旧版本把这个选择记在 data.preferences：标记文件还不存在时读一次旧位置迁过来 */
const BREW_PRIORITY_FILE = 'brew_path_priority';
const KEY_BREW_PATH_PRIORITY = 'brew_path_priority';

export class BrewPathPrefs {

  private static pathOf(ctx: common.Context): string {
    try {
      return BrewPathPrefs.pathIn(ctx.filesDir);
    } catch (_) {
      return '';
    }
  }

  /** 标记文件在某个 files 目录下的路径（EnvStore 的跨进程盯梢取它的修改时间用） */
  static pathIn(filesDir: string): string {
    return filesDir ? `${filesDir}/${BREW_PRIORITY_FILE}` : '';
  }

  /** 磁盘上此刻的值。null = 读不出（拿不到上下文目录、文件还不存在、内容不是 "1"/"0"）。
   *  读不出时调用方保留现有值：当成 false 会在一次读失败里把用户开着的选择
   * 翻成关闭。 */
  static read(ctx: common.Context): boolean | null {
    const path: string = BrewPathPrefs.pathOf(ctx);
    if (path === '') { return null; }
    let text: string = '';
    try {
      text = fs.readTextSync(path);
    } catch (_) {
      return null;
    }
    text = text.trim();
    if (text === '1') { return true; }
    if (text === '0') { return false; }
    return null;
  }

  /** 写入并落盘（临时文件写满、读回核对一致后才替换原文件——写不成时原文件不动）。
   *  返回 false = 没保存成功，调用方要如实告知"选择未能保存"*/
  static write(ctx: common.Context, on: boolean): boolean {
    const path: string = BrewPathPrefs.pathOf(ctx);
    if (path === '') { return false; }
    return DevEnvPaths.writeFileExact(path, on ? '1' : '0');
  }

  /** 本进程的位与磁盘对齐。开关可以经 MCP（托盘进程）切换，页面所在进程要到下次回前台
   *  才重新水化——在此之前页面上的开关还是旧值，点一下得到的是相反的结果。页面出现时
   *  调一次：磁盘上的值与进程内的位不同就改过来；读不出时保留现有值 */
  static sync(ctx: common.Context | undefined | null): boolean {
    const disk: boolean | null = ctx !== undefined && ctx !== null ? BrewPathPrefs.read(ctx) : null;
    if (disk !== null && disk !== DevEnvPaths.brewPathPriority) {
      DevEnvPaths.brewPathPriority = disk;
      AppStorage.setOrCreate('brew_path_priority', disk);
    }
    return DevEnvPaths.brewPathPriority;
  }

  /** 启动水化用：标记文件还不存在时读一次旧存储（data.preferences）迁入标记文件；两处都读不出
   *  按"没开过"处理。标记文件在、内容却不是 "1"/"0"（损坏）时按 ~/.zshrc 的实况推断：
   *  托管块里的 eval 行排在所有 PATH 行之后（Homebrew 排在最前）算开过，其余算没开过，
   *  推断出来的值写回标记文件——不写回的话，页面会一律显示"关"，而 ~/.zshrc 还是按"开"写的。
   *  只在标记文件确实不存在时才迁移：标记文件在、只是这一次读失败（或内容
   *  不是 "1"/"0"）时，拿旧存储的值回写会把用户已经做出的选择盖掉——旧存储里是上一个版本
   *  留下的值，用户之后在页面上改过，改动只落在标记文件里。迁移写入前再读一次标记文件：
   *  等待旧存储期间页面已经写入了新值，迟到的旧值不能覆盖它 */
  static async get(ctx: common.Context): Promise<boolean> {
    const v: boolean | null = BrewPathPrefs.read(ctx);
    if (v !== null) { return v; }
    if (BrewPathPrefs.fileExists(ctx)) {
      // 标记文件在却读不出（内容损坏）：按 ~/.zshrc 实况推断并写回，页面上的开关与文件保持一致
      const inferred: boolean = DevEnvPaths.brewShellenvState() === 'managed-after';
      DevEnvPaths.brewPathPriority = inferred;
      BrewPathPrefs.write(ctx, inferred);
      return inferred;
    }
    const legacy: boolean = await BrewPathPrefs.legacyGet(ctx);
    const again: boolean | null = BrewPathPrefs.read(ctx);
    if (again !== null) { return again; }
    if (BrewPathPrefs.fileExists(ctx)) { return DevEnvPaths.brewPathPriority; }
    BrewPathPrefs.write(ctx, legacy);
    return legacy;
  }

  /** 标记文件是否已经存在。fs.accessSync 返回 boolean；抛错时按"存在"处理（宁可不做
   *  迁移，也不冒覆盖用户选择的风险） */
  private static fileExists(ctx: common.Context): boolean {
    const path: string = BrewPathPrefs.pathOf(ctx);
    if (path === '') { return false; }
    try {
      return fs.accessSync(path);
    } catch (_) {
      return true;
    }
  }

  private static async legacyGet(ctx: common.Context): Promise<boolean> {
    try {
      const pref = await dataPreferences.getPreferences(ctx, PREF_FILE);
      const v = await pref.get(KEY_BREW_PATH_PRIORITY, false);
      return v === true || v === 'true';
    } catch (_) {
      return false;
    }
  }
}
