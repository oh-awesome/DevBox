/**
 * C / C++ 工具链探测
 *
 * 查找顺序：DevBox 安装的命令行工具（~/usr/local/bin 里的命令 → 版本目录里的位置），
 * 都没有再退到 PATH。探测前先执行一遍 ~/.zshrc 里 DevBox 托管块的环境设置
 * （DevEnvPaths.managedEnvPrefix），所以这个 PATH 和新开的终端一致——应用进程自己的 PATH 里
 * 没有 DevBox 装的工具目录。路径一律取解析软链接之后的真实位置：clang 按「自己被调用时
 * 所在的目录」找系统头文件和启动文件，经过 ~/usr/local/bin 里的软链接调用时找不到 sysroot
 * （features.h not found、链接时 cannot open Scrt1.o），所以探测时逐个
 * 候选先解析出真实位置，再做一次预处理检查（找得到系统头文件和 C++ 标准库头文件），
 * 过不了的换下一个候选。
 * 「C / C++」页的状态显示和 Conan 页的编译器显示都用这一份判定。
 * Conan 的默认 profile 里不写编译器路径，只写 clang / clang++，构建时按 PATH 找；
 * 这里探测到的就是按同样的顺序找到的那个 clang。
 * 探测之前有一处会动文件：按名字调用的 clang 不能用、并且落在 ~/usr/local/bin 里指向命令行工具
 * 目录的 clang 链接上时，把这个链接和 clang++ 的链接清掉（healByNameCmd）。
 */
import { DevTask } from './DevTask';
import { DevEnvPaths } from './DevEnvPaths';
import Logger from './Logger';

const TAG: string = 'CppToolchain';
const HOME_DIR: string = '/storage/Users/currentUser';
/** DevBox 所有工具的命令目录 */
const BIN_DIR: string = `${HOME_DIR}/usr/local/bin`;
/** 命令行工具包里 CMake / Ninja 所在目录（安装后在 ~/usr/local/bin 有同名链接） */
const CLT_CMAKE_BIN: string = `${HOME_DIR}/usr/local/commandline-tools/current/sdk/default/openharmony/native/build-tools/cmake/bin`;
/** 命令行工具包里 clang 所在目录（同上；~/usr/local/bin/clang 这个链接丢了时从这里还能找到） */
const CLT_LLVM_BIN: string = `${HOME_DIR}/usr/local/commandline-tools/current/sdk/default/openharmony/native/llvm/bin`;
/** 页面上按这个顺序逐行显示 */
const TOOL_NAMES: string[] = ['clang', 'cmake', 'ninja', 'make'];

export class CppToolInfo {
  /** 工具名（clang / cmake / ninja / make） */
  name: string = '';
  /** 可执行文件的真实路径；没找到、或找到了但不能用（编译器找不到系统头文件）为空 */
  path: string = '';
  /** 版本号（clang 15.0.4 → 15.0.4）；取不到为空 */
  version: string = '';
  /** 仅 clang：同目录的 clang++（能编译 C++ 才有；没有为空） */
  cppPath: string = '';
}

function candidateDirs(tool: string): string[] {
  const dirs: string[] = [BIN_DIR];
  if (tool === 'cmake' || tool === 'ninja') {
    dirs.push(CLT_CMAKE_BIN);
  } else if (tool === 'clang') {
    dirs.push(CLT_LLVM_BIN);
  }
  return dirs;
}

/** 一次探测一个工具：候选路径逐个试 → 解析出真实路径 → 执行 --version 确认它能跑；
 *  编译器再加一道预处理检查（找不到系统头文件的编译器等于没有） */
function probeCmd(tool: string): string {
  const driver: boolean = tool === 'clang';
  const dirs: string[] = candidateDirs(tool);
  let cands: string = '';
  for (let i = 0; i < dirs.length; i++) {
    cands += ` '${dirs[i]}/${tool}'`;
  }
  cands += ` "$(command -v '${tool}' 2>/dev/null)"`;
  let cmd: string = `n='${tool}'; p=''; v=''`;
  cmd += `; for c in${cands}; do [ -n "$p" ] && break; [ -x "$c" ] || continue`;
  cmd += `; r=$(readlink -f "$c" 2>/dev/null); [ -x "$r" ] || r="$c"`;
  // 设备上有 timeout 才限时（没有它也能探测，只是不防个别工具卡住）
  cmd += `; if command -v timeout >/dev/null 2>&1; then v=$(timeout 5 "$r" --version 2>/dev/null); rc=$?; ` +
    `else v=$("$r" --version 2>/dev/null); rc=$?; fi`;
  cmd += `; v=$(echo "$v" | head -n 1)`;
  // rc≠0（或没取到版本）= 这个候选不能跑，换下一个
  cmd += `; if [ "$rc" != "0" ] || [ -z "$v" ]; then v=''; continue; fi`;
  if (driver) {
    // 预处理检查：能找到系统头文件、能找到 C++ 标准库。C 或 C++ 有一边找不到头文件就换下一个候选
    // （只做预处理、不链接：够快，页面每次进入都要跑；坏链接的失败现象正是找不到头文件）
    cmd += `; u=''; if echo '#include <features.h>' | "$r" -E -x c - >/dev/null 2>&1; then u=1; fi`;
    cmd += `; if [ -n "$u" ] && [ -x "$r++" ] && echo '#include <iostream>' | "$r++" -E -x c++ - >/dev/null 2>&1; then u=1; else u=''; fi`;
    cmd += `; [ -n "$u" ] || continue`;
  }
  cmd += `; p="$r"`;
  cmd += `; done`;
  cmd += `; echo "DBXTOOL|$n|$p|$v"`;
  return cmd;
}

function shellOut(cmd: string): Promise<string> {
  return new Promise<string>((resolve: (out: string) => void) => {
    let out: string = '';
    DevTask.shell(cmd, (line: string, _isErr: boolean) => { out += line + '\n'; },
      (_ok: boolean, _detail: string) => { resolve(out); });
  });
}

/** "clang version 15.0.4" / "cmake version 3.28.2" / "1.12.1" / "GNU Make 4.4" → 版本号 */
export function parseToolVersion(raw: string): string {
  const t: string = raw.trim();
  if (t === '') { return ''; }
  let m: RegExpMatchArray | null = t.match(/version\s+v?(\d+(?:\.\d+)+)/);
  if (m === null) {
    m = t.match(/Make\s+(\d+(?:\.\d+)+)/);
  }
  if (m === null) {
    m = t.match(/(\d+\.\d+(?:\.\d+)?)/);
  }
  return m === null ? '' : m[1];
}

/** 从探测输出里取一条工具的结果（输出含多行时只认带标记的那一行） */
function parseProbe(out: string, tool: string): CppToolInfo {
  const info: CppToolInfo = new CppToolInfo();
  info.name = tool;
  const mark: string = `DBXTOOL|${tool}|`;
  const lines: string[] = out.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const idx: number = lines[i].indexOf(mark);
    if (idx < 0) { continue; }
    const fields: string[] = lines[i].substring(idx + mark.length).split('|');
    info.path = fields.length > 0 ? fields[0].trim() : '';
    info.version = fields.length > 1 ? parseToolVersion(fields[1]) : '';
    break;
  }
  return info;
}

export class CppToolchain {
  /** 工具名清单（页面逐行显示用） */
  static toolNames(): string[] {
    return TOOL_NAMES.slice();
  }

  /** 探测一个工具 */
  static async probe(tool: string): Promise<CppToolInfo> {
    try {
      // clang：探测之前先清掉早先的安装方式留下的 ~/usr/local/bin/clang 链接（见 healByNameCmd）
      const heal: string = tool === 'clang' ? CppToolchain.healByNameCmd() : '';
      const out: string = await shellOut(DevEnvPaths.managedEnvPrefix() + heal + probeCmd(tool));
      CppToolchain.noteHealed(out);
      return parseProbe(out, tool);
    } catch (e) {
      Logger.warn(TAG, `probe ${tool} failed: ${JSON.stringify(e)}`);
      const info: CppToolInfo = new CppToolInfo();
      info.name = tool;
      return info;
    }
  }

  /** 探测全部工具（一次 shell 调用） */
  static async probeAll(): Promise<CppToolInfo[]> {
    const list: CppToolInfo[] = [];
    let out: string = '';
    try {
      let cmd: string = '';
      for (let i = 0; i < TOOL_NAMES.length; i++) {
        cmd += (i > 0 ? '; ' : '') + probeCmd(TOOL_NAMES[i]);
      }
      // 探测之前先清掉早先的安装方式留下的 ~/usr/local/bin/clang 链接（见 healByNameCmd），本批工具只做一次
      out = await shellOut(DevEnvPaths.managedEnvPrefix() + CppToolchain.healByNameCmd() + cmd);
    } catch (e) {
      Logger.warn(TAG, `probeAll failed: ${JSON.stringify(e)}`);
    }
    CppToolchain.noteHealed(out);
    for (let i = 0; i < TOOL_NAMES.length; i++) {
      list.push(parseProbe(out, TOOL_NAMES[i]));
    }
    return list;
  }

  /** 两次预处理各限 5 秒（设备上有 timeout 才限时；用函数包一层，不依赖变量分词）：编译器
   *  卡住时调用方不至于一直等在这一次检查上 */
  private static readonly LIMITER: string =
    `t(){ if command -v timeout >/dev/null 2>&1; then timeout 5 "$@"; else "$@"; fi; }; `;

  /** 一对指定的编译器能不能用（和探测同一判据）：一段 shell 条件，成立时退出码为 0。
   *  c / cpp 可以是路径，也可以是命令名（按 PATH 找）。只看文件在不在不够——
   *  ~/usr/local/bin/clang 这个链接在，经过它却找不到系统头文件。用之前要先放上 LIMITER 里的函数 t */
  private static usableCond(c: string, cpp: string): string {
    const q = (s: string): string => `'${s.replace(/'/g, `'\\''`)}'`;
    const hasCpp: string = cpp.indexOf('/') >= 0 ? `[ -x ${q(cpp)} ]` : `command -v ${q(cpp)} >/dev/null 2>&1`;
    return `( echo '#include <features.h>' | t ${q(c)} -E -x c - >/dev/null 2>&1 && ${hasCpp} && ` +
      `echo '#include <iostream>' | t ${q(cpp)} -E -x c++ - >/dev/null 2>&1 )`;
  }

  /** 判断一对指定的编译器能不能用：返回一段 shell，执行后输出 OK / BAD */
  static usableTest(c: string, cpp: string): string {
    return CppToolchain.LIMITER + CppToolchain.usableCond(c, cpp) + ` && echo OK || echo BAD`;
  }

  /** 探测之前的一段（前面接 managedEnvPrefix，PATH 和新开终端一致）：按名字调用的 clang 不能用
   *  （usableCond，命令名按 PATH 解析），并且 ~/usr/local/bin/clang 是指向命令行工具目录的链接时，
   *  把 clang、clang++ 这两个链接清掉。
   *  这两个链接只有早先的安装清单会建：clang 按「自己被调用时所在的目录」
   *  找系统头文件，经过这个链接调用就找不到。按早先的清单装过命令行工具、之后没有卸载重装的设备上
   *  链接至今还在，而早先的清单把 ~/usr/local/bin 的 PATH 行放在最后（最优先），新开终端和 Conan 构建里
   *  按名字调用的 clang 就落在它上面。清掉之后按名字找到的是命令行工具目录里的那一个。
   *  只清指向 DevBox 安装的命令行工具目录的链接，用户自己链到别处的同名文件不动；按名字调用本来
   *  就能用时什么都不动（以后的清单如果又提供这两个链接，这里不会把它们清掉）。
   *  真的清掉了时输出一行 DBXHEAL|<命令名> */
  private static healByNameCmd(): string {
    // usableCond 里用到函数 t（LIMITER）：这一段必须自己带上它，探测命令前面没有别处定义过
    //（漏了它时 t 找不到、判断恒为"不能用"，链接只要在就被清掉）
    let cmd: string = CppToolchain.LIMITER + `if ! ${CppToolchain.usableCond('clang', 'clang++')}; then `;
    cmd += `for n in clang 'clang++'; do L='${BIN_DIR}/'"$n"; [ -L "$L" ] || continue; `;
    cmd += `T=$(readlink "$L" 2>/dev/null); `;
    cmd += `case "$T" in '${HOME_DIR}/usr/local/commandline-tools/'*|../commandline-tools/*) `;
    cmd += `rm -f "$L" && echo "DBXHEAL|$n";; esac; done; fi; `;
    return cmd;
  }

  /** 探测输出里有 DBXHEAL| 行 = 这次探测清掉了旧链接，记一条日志 */
  private static noteHealed(out: string): void {
    const lines: string[] = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      const idx: number = lines[i].indexOf('DBXHEAL|');
      if (idx >= 0) {
        Logger.info(TAG, `removed stale link ~/usr/local/bin/${lines[i].substring(idx + 8).trim()}`);
      }
    }
  }

  /** 同上，但先执行 ~/.zshrc 里 DevBox 托管块的环境设置：命令名按新开终端的 PATH 解析 */
  static envUsableTest(c: string, cpp: string): string {
    return DevEnvPaths.managedEnvPrefix() + CppToolchain.usableTest(c, cpp);
  }

  /** 探测 C 编译器（Conan profile 用）；找不到可用的时 path 为空 */
  static async probeClang(): Promise<CppToolInfo> {
    const info: CppToolInfo = await CppToolchain.probe('clang');
    if (info.path !== '') {
      // clang++ 与 clang 并排才有（上面的预处理检查已经确认它找得到 C++ 标准库头文件）
      info.cppPath = `${info.path}++`;
    }
    return info;
  }
}
