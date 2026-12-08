/**
 * DevEnvHeal —— 自愈链（两应用启动/探测时各自执行的幂等操作）
 *
 * 协议对齐：PolarisTerm DEVENV-SPEC（§4.1-§4.3 / §5 / §7.3）
 * 红线 R7：任一方装卸后必须跑完整自愈链，保证对方探测到的环境自洽
 *
 * 自愈链（dvDetect 后按此顺序执行）：
 * 1. python 裸名别名（§4.1）
 * 2. pip console-scripts 补链（§4.2）
 * 3. npm/npx shim（§4.3）
 *
 * 注 1：brew 的终端环境注册（§5）不在自愈链里——由 brew 页 refresh()、MCP brew_install 装完回调、
 * MCP brew_priority 拨开关时维护托管块里那一行官方 eval（DevEnvPaths.ensureBrewShellenv）。
 * 注 2：Conan 的默认 profile 也不在自愈链里——由 Conan 页（PkgRepository.ensureConanReadyAsync）
 * 按设备上探测到的编译器生成和修正，不在这里写固定的
 * os=HarmonyOS / clang 12——固定的值和实际环境不符。
 *
 * 不维护 CA bundle：不生成 ~/.ohpcd-ca-bundle.pem——
 * DevBox 自身 HTTPS 走系统 curl（-fsS 原生验证）与 request.agent，不依赖该文件；
 * 存量文件不删不动。
 */

import fs from '@ohos.file.fs';
import { execSync } from 'libdevbox_native.so';

export class DevEnvHeal {

  private static startupRan: boolean = false;

  // ─── 1. Python 裸名别名（§4.1） ──────────────────────────

  /**
   * python3 → python3.12、pip3 → pip3.12
   * dvDetect 侧幂等补链：python 已装但裸名缺 → 补
   */
  // ─── 2. pip console-scripts 补链（§4.2） ─────────────────

  // ─── 3. npm/npx shim（§4.3） ─────────────────────────────

  /**
   * npm/npx 是 JS 脚本无 shebang 处理（toybox sh 经 PATH 调用时 $0 无路径）
   * 安装 node 后幂等写 shim：
   *   #!/system/bin/sh
   *   exec "<nodeBin>/node" "<npm-cli.js 绝对路径>" "$@"
   */
  // ─── 工具方法 ─────────────────────────────────────────────

  private static ensureDir(path: string): void {
    try {
      if (!fs.accessSync(path)) {
        fs.mkdirSync(path, true);
      }
    } catch (_) {
    }
  }

  /** 链接有效性：自身存在（lstat 不跟链）且目标可达（stat 跟链）——悬空链接判 false */
  private static linkValid(path: string): boolean {
    try {
      fs.lstatSync(path);   // 自身存在（含悬空链接）
    } catch (_) {
      return false;         // 不存在
    }
    try {
      fs.statSync(path);    // 跟随链接：悬空会抛
      return true;
    } catch (_) {
      return false;         // 悬空
    }
  }

  private static createLink(target: string, linkPath: string): void {
    try {
      // 确保父目录存在
      const parent = linkPath.substring(0, linkPath.lastIndexOf('/'));
      DevEnvHeal.ensureDir(parent);
      // 已存在（含悬空链接）则先删——accessSync 跟链，悬空返回 false 会漏删导致 symlink EEXIST
      try {
        fs.lstatSync(linkPath);
        fs.unlinkSync(linkPath);
      } catch (_) {
      }
      fs.symlinkSync(target, linkPath);
    } catch (e) {
      console.error(`[DevEnvHeal] createLink ${linkPath} -> ${target}: ${e}`);
    }
  }

  private static chmodExecutable(path: string): void {
    // fs 无 chmod API，保留 shell
    try {
      execSync(`chmod +x '${path}'`);
    } catch (_) {
    }
  }
}
