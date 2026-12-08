/**
 * C / C++ 工具链页
 *
 * 使用者往往不清楚 C++ 环境该怎么装，装好之后又检测不到
 * 可用的 clang。这一页把 C / C++ 开发要用的工具集中显示：每项给出检测结果，
 * 缺的可以就地安装。编译器的探测结果同时写进 Conan 的默认配置（PkgRepository），
 * 两处用的是同一份判定（utils/CppToolchain）。
 */
import { DevTheme } from '../common/DevTheme';
import { DevPageHeader, DevCard, DevBtn, DevChip, DevCmdLine, DevRowProgress, DevToast } from '../common/component';
import { CppToolchain, CppToolInfo } from '../utils/CppToolchain';
import { RepoVersion } from '../utils/ArtifactsRepo';
import { RuntimeMgr } from '../utils/RuntimeMgr';
import { EnvStore } from '../utils/EnvStore';
import { BrewEnv } from '../utils/BrewEnv';
import { TaskQueue } from '../utils/TaskQueue';
import { DevTask } from '../utils/DevTask';

/** 命令行工具一个包装齐 clang、CMake、Ninja；Make 是单独的包 */
const CLT: string = 'commandline-tools';
const CLT_LABEL: string = '命令行工具';
/** 名称一列的宽度：工具链四行、包管理两行上下对齐 */
const NAME_WIDTH: number = 140;
/** 版本号、芯片、按钮统一这个高度，各行等高 */
const TRAILING_HEIGHT: number = 32;
/** 「快速开始」第 3 步的第一条命令：在当前目录生成 hello.cpp，程序打印一行 Hello, Harmony!
 *  写成单行是为了能整条复制进终端；命令里的 \n 是 printf 的换行转义 */
const HELLO_CPP_CMD: string = 'printf \'#include <iostream>\\nint main() {\\n  std::cout << "Hello, Harmony!" << std::endl;\\n  return 0;\\n}\\n\' > hello.cpp';

/** 工具链里的一行 */
class CppToolRow {
  /** 探测用的命令名 */
  name: string = '';
  label: string = '';
  hint: string = '';
  /** 缺了以后要装的工具包 */
  pkg: string = '';
  version: string = '';
}

function baseRows(): CppToolRow[] {
  const rows: CppToolRow[] = [];
  let r: CppToolRow = new CppToolRow();
  r.name = 'clang';
  r.label = 'clang / clang++';
  r.hint = 'C / C++ 编译器';
  r.pkg = CLT;
  rows.push(r);
  r = new CppToolRow();
  r.name = 'cmake';
  r.label = 'CMake';
  r.hint = '构建系统生成器';
  r.pkg = CLT;
  rows.push(r);
  r = new CppToolRow();
  r.name = 'ninja';
  r.label = 'Ninja';
  r.hint = '构建工具';
  r.pkg = CLT;
  rows.push(r);
  r = new CppToolRow();
  r.name = 'make';
  r.label = 'Make';
  r.hint = 'Makefile 构建工具';
  r.pkg = 'make';
  rows.push(r);
  return rows;
}

@Component
export struct CppManager {
  @StorageProp('themeMode') themeReact: string = 'dark';
  /** 已装快照的纪元：回到本页时先重读账本并重扫目录（EnvStore.ensureLocal），扫完纪元会变。
   *  卸载也可能是在别的进程里做的（MCP 的 uninstall_tool 在托盘进程里执行），不重扫的话
   *  本页会把"已卸载"显示成"已安装，但没有检测到" */
  @StorageProp('runtime_epoch') @Watch('onEpoch') runtimeEpoch: number = 0;
  /** 先摆好四行（探测完成前显示加载圈），探测后回填版本 */
  @State rows: CppToolRow[] = baseRows();
  @State probing: boolean = true;
  /** 本页发起、正在安装（或排队）的工具包 */
  @State busyPkg: string = '';
  @State progressPct: number = 0;
  @State progressText: string = '';
  /** 已经装过、却没有检测到对应工具的包：这一类标「未检测到」，不标「未安装」 */
  @State brokenPkgs: string[] = [];
  @State conanVer: string = '';
  @State brewVer: string = '';
  /** 本页发起的那次安装装的版本：移出队列时要靠它拼出任务名 */
  private busyVer: string = '';

  aboutToAppear(): void {
    EnvStore.ensureRemote(false);
    // 先让已装快照对一遍账本和目录：别的进程里卸载过的工具，本进程的快照还是旧的。
    // 重扫完成后纪元变化，onEpoch 会再检测一次
    EnvStore.ensureLocal();
    this.probe();
    this.checkPm();
  }

  /** 已装快照更新了（重扫完成，或者本进程安装、卸载完成）：重新检测，
   *  「未安装」和「未检测到」按新的快照区分；两个包管理器的版本也要重查
   *  （不重查的话，经 MCP 卸载 HarmonyBrew 之后这一行会一直显示旧版本号） */
  private onEpoch(): void {
    this.probe();
    this.checkPm();
  }

  /** 逐项检测（一次 shell 调用）；装完或回到本页时重跑 */
  private probe(): void {
    this.probing = true;
    CppToolchain.probeAll().then((list: CppToolInfo[]) => {
      const rows: CppToolRow[] = baseRows();
      // 按工具名对号（不靠数组下标：行顺序与探测顺序各自独立）
      for (let i = 0; i < rows.length; i++) {
        for (let k = 0; k < list.length; k++) {
          if (list[k].name === rows[i].name) {
            rows[i].version = list[k].version;
          }
        }
      }
      const broken: string[] = [];
      // 另一个进程（托盘进程，经 MCP）此刻正在装或卸的工具包，没有就是空串
      const crossPkg: string = RuntimeMgr.crossProcessBusy().split(' ')[0];
      for (let i = 0; i < rows.length; i++) {
        const r: CppToolRow = rows[i];
        // 正在安装、卸载的工具包不标「未检测到」：解压时版本目录就已经出现，目录一变页面会重新检测，
        // 这时命令链接还没建，会被当成"装过却检测不到"（解压期间 clang、CMake、
        // Ninja 三行从「未安装」变成「未检测到」）。安装结束后会再检测一次，届时按实际结果区分。
        // 任务不一定是本页发起的：别的页面、另一个进程（经 MCP）发起的同样算
        if (r.version === '' && broken.indexOf(r.pkg) < 0 && !this.pkgBusy(r.pkg, crossPkg) &&
          RuntimeMgr.installedNow(r.pkg).vers.length > 0) {
          broken.push(r.pkg);
        }
      }
      this.rows = rows;
      this.brokenPkgs = broken;
      this.probing = false;
    });
  }

  /** 这个工具包此刻是不是正在安装或卸载：本页发起的看本页的记录，别的页面发起的看运行时队列，
   *  另一个进程发起的看任务锁里记的包名（crossPkg，没有就是空串） */
  private pkgBusy(pkg: string, crossPkg: string): boolean {
    if (pkg === this.busyPkg || pkg === crossPkg) {
      return true;
    }
    const installPrefix: string = `install_${pkg}_`;
    const uninstallPrefix: string = `uninstall_${pkg}_`;
    const snap = TaskQueue.snapshot();
    for (let i = 0; i < snap.length; i++) {
      if (snap[i].group === 'runtime' &&
        (snap[i].id.startsWith(installPrefix) || snap[i].id.startsWith(uninstallPrefix))) {
        return true;
      }
    }
    return false;
  }

  /** 两个包管理器的版本（一次 shell 调用）；没有装的留空 */
  private checkPm(): void {
    const script: string =
      `echo "CONAN|$($HOME/usr/local/bin/python3 -m conans.conan --version 2>/dev/null | head -n 1)"; ` +
      `echo "BREW|$(${BrewEnv.entry()} --version 2>/dev/null | head -n 1)"`;
    const out: string[] = [];
    DevTask.shell(script, (t: string, _e: boolean) => {
      out.push(t);
    }, (_ok: boolean, _d: string) => {
      for (let i = 0; i < out.length; i++) {
        const line: string = out[i].trim();
        if (line.indexOf('CONAN|') === 0) {
          this.conanVer = this.verOf(line.substring(6));
        } else if (line.indexOf('BREW|') === 0) {
          this.brewVer = this.verOf(line.substring(5));
        }
      }
    });
  }

  /** 输出里的版本号（如 Conan version 2.9.1 → 2.9.1） */
  private verOf(out: string): string {
    const m: RegExpMatchArray | null = out.match(/(\d+[\d.]*[a-z0-9_.-]*)/i);
    return m === null ? '' : m[0];
  }

  /** 命令行工具带的三个工具是否都已检测到（Make 不算） */
  private cltReady(): boolean {
    for (let i = 0; i < this.rows.length; i++) {
      if (this.rows[i].pkg === CLT && this.rows[i].version === '') {
        return false;
      }
    }
    return true;
  }

  /** 还缺的工具包（去掉重复；探测完成前为空），按工具链里的先后顺序 */
  private missingPkgs(): string[] {
    const out: string[] = [];
    if (this.probing) {
      return out;
    }
    for (let i = 0; i < this.rows.length; i++) {
      const r: CppToolRow = this.rows[i];
      if (r.version === '' && out.indexOf(r.pkg) < 0) {
        out.push(r.pkg);
      }
    }
    return out;
  }

  /** 工具包在页面上的叫法 */
  private pkgLabel(pkg: string): string {
    if (pkg === CLT) {
      return CLT_LABEL;
    }
    return pkg === 'make' ? 'Make' : pkg;
  }

  /** 命令行工具里还缺的几个工具（clang、CMake、Ninja 的子集），按工具链里的行顺序 */
  private missingCltTools(): string[] {
    const out: string[] = [];
    for (let i = 0; i < this.rows.length; i++) {
      const r: CppToolRow = this.rows[i];
      if (r.pkg === CLT && r.version === '') {
        out.push(r.name === 'clang' ? 'clang' : r.label);
      }
    }
    return out;
  }

  /** 安装按钮只放在每个工具包缺的第一行：一个包装一次，clang、CMake、Ninja 不各放一个 */
  private ownsInstall(r: CppToolRow): boolean {
    for (let i = 0; i < this.rows.length; i++) {
      const cur: CppToolRow = this.rows[i];
      if (cur.pkg !== r.pkg || cur.version !== '') {
        continue;
      }
      return cur.name === r.name;
    }
    return false;
  }

  /** 工具链列表下面的一句说明：命令行工具缺的时候说它带什么、多大；
   *  装过却检测不到的说怎么修。只缺 Make 时不用说明。
   *  早先的安装方式留下的 ~/usr/local/bin/clang 链接不在这里提示：探测时已经清掉（CppToolchain.healByNameCmd） */
  private toolchainHint(): string {
    const missing: string[] = this.missingPkgs();
    if (missing.indexOf(CLT) >= 0) {
      return this.brokenPkgs.indexOf(CLT) >= 0
        ? `${CLT_LABEL}已安装，但没有检测到 ${this.missingCltTools().join('、')}。` +
          `到「通用工具」页卸载${CLT_LABEL}，再回到本页点「安装${CLT_LABEL}」可以修复。`
        : `${CLT_LABEL}包含 clang、CMake 和 Ninja，约 1 GB。`;
    }
    if (missing.indexOf('make') >= 0 && this.brokenPkgs.indexOf('make') >= 0) {
      return 'Make 已安装，但没有检测到 make 命令。到「通用工具」页卸载 Make，再回到本页点「安装 Make」可以修复。';
    }
    return '';
  }

  private clearBusy(): void {
    this.busyPkg = '';
    this.busyVer = '';
    this.progressPct = 0;
    this.progressText = '';
  }

  private install(pkg: string): void {
    if (this.busyPkg !== '') {
      // 本页一次只装一个（任务和进度显示都只记一个包）：等当前这个完成后再点。
      // 不提示的话，点了只是按钮闪一下又弹回来
      DevToast.show('已有任务进行中（本页或 AI/MCP 通道），请稍候重试');
      return;
    }
    const vers: RepoVersion[] = EnvStore.available(pkg);
    if (vers.length === 0) {
      DevToast.show('工具目录还没加载好，请稍后再试');
      EnvStore.refreshAll();
      return;
    }
    this.busyPkg = pkg;
    this.busyVer = vers[0].ver;
    this.progressPct = 0;
    this.progressText = '';
    RuntimeMgr.installTool(pkg, vers[0],
      (pct: number, text: string) => {
        this.progressPct = pct;
        this.progressText = text;
      },
      (ok: boolean, msg: string) => {
        // 排队中被取消：这次没有装，提示由取消动作给出
        if (RuntimeMgr.dropped(msg)) {
          this.clearBusy();
          return;
        }
        // 同一个包已在队列里（别的页面或 AI/MCP 通道发起的）：这次没有产生任务，
        // 忙碌显示不留在本页
        if (msg.startsWith('已在队列')) {
          DevToast.show(msg);
          this.clearBusy();
          return;
        }
        this.clearBusy();
        if (ok) {
          DevToast.ok(`${this.pkgLabel(pkg)} 安装完成`);
        } else if (RuntimeMgr.ledgerFailed(msg)) {
          // 账本读不出时重装同样登记不上，不能说"重新安装可修复"（与语言页的回执同一规则）
          DevToast.show(RuntimeMgr.ledgerUnreadable(msg)
            ? `${msg}。重新安装无法修复安装记录：请检查安装账本文件是否可读、内容是否完整`
            : `${msg}。卸载后重新安装可修复安装记录`);
        } else {
          DevToast.show(msg);
        }
        // 失败时后台还在清理残留，稍等再检测
        setTimeout(() => {
          this.probe();
        }, ok ? 300 : 1500);
      });
  }

  /** 还在排队的先移出队列；已经在下载、解压的走安装执行器的取消（下载中的部分会删除） */
  private cancelInstall(): void {
    if (this.busyPkg === '') {
      return;
    }
    if (TaskQueue.dequeue(`install_${this.busyPkg}_${this.busyVer}`)) {
      DevToast.show('已从队列移除');
      return;
    }
    RuntimeMgr.cancel();
    DevToast.show('正在取消…');
  }

  private openPage(page: string): void {
    AppStorage.setOrCreate('nav_request', page);
  }

  /** 名称一列：等宽字体、中等字重，和通用工具列表、语言页的版本行同一写法 */
  @Builder
  nameText(text: string) {
    Text(text)
      .fontSize(DevTheme.FS_H3)
      .fontWeight(FontWeight.Medium)
      .fontFamily(DevTheme.MONO_FONT)
      .fontColor(DevTheme.TEXT_PRIMARY)
      .width(NAME_WIDTH)
  }

  @Builder
  toolRow(r: CppToolRow) {
    Row({ space: 10 }) {
      this.nameText(r.label)
      Text(r.hint)
        .fontSize(DevTheme.FS_CAPTION)
        .fontColor(DevTheme.TEXT_TERTIARY)
        .layoutWeight(1)

      if (this.probing) {
        LoadingProgress().width(14).height(14).color(DevTheme.PRIMARY)
      } else if (r.version !== '') {
        Text(r.version)
          .fontSize(DevTheme.FS_LABEL)
          .fontFamily(DevTheme.MONO_FONT)
          .fontColor(DevTheme.TEXT_SECONDARY)
          .height(TRAILING_HEIGHT)
      } else {
        DevChip({
          text: this.brokenPkgs.indexOf(r.pkg) >= 0 ? '未检测到' : '未安装',
          tone: this.brokenPkgs.indexOf(r.pkg) >= 0 ? 'warning' : 'neutral',
          mono: false,
        })
        if (this.ownsInstall(r)) {
          if (this.busyPkg === r.pkg) {
            // 进度区和取消按钮并排放在这一行里。不要把它们包进一个定宽的 Row：否则取消按钮
            // 会排到那个 Row 的外面，默认窗口大小下被卡片右边缘裁掉
            this.installProgress()
            DevBtn({
              text: '取消',
              buttonSize: 'mini',
              plain: true,
              onTap: () => {
                this.cancelInstall();
              },
            })
          } else {
            DevBtn({
              // 「安装命令行工具」「安装 Make」
              text: r.pkg === CLT ? `安装${CLT_LABEL}` : `安装 ${this.pkgLabel(r.pkg)}`,
              buttonSize: 'mini',
              onTap: () => {
                this.install(r.pkg);
              },
            })
          }
        }
      }
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  /** 本页发起的那次安装：排队中显示位次，开始后显示进度条（取消按钮由调用处放在右侧） */
  @Builder
  installProgress() {
    Row({ space: 8 }) {
      if (this.progressText.indexOf('已加入队列') === 0) {
        Text(this.progressText)
          .fontSize(DevTheme.FS_CAPTION)
          .fontColor(DevTheme.TEXT_TERTIARY)
      } else if (this.progressPct < 2) {
        LoadingProgress().width(14).height(14).color(DevTheme.PRIMARY)
        Text('准备安装')
          .fontSize(DevTheme.FS_CAPTION)
          .fontColor(DevTheme.TEXT_TERTIARY)
      } else {
        DevRowProgress({
          progress: this.progressPct,
          trailingText: `${this.progressPct}%`,
          trailingWidth: 44,
        })
      }
    }
    .width(216)
    .alignItems(VerticalAlign.Center)
  }

  /** 包管理的一行。版本在本方法里读状态：从调用处按值传进来，检测结果回来后不会刷新 */
  @Builder
  pkgRow(name: string, desc: string, page: string) {
    Row({ space: 10 }) {
      this.nameText(name)
      Text(desc)
        .fontSize(DevTheme.FS_CAPTION)
        .fontColor(DevTheme.TEXT_TERTIARY)
        .layoutWeight(1)

      if (page === 'conan') {
        if (this.conanVer !== '') {
          Text(this.conanVer)
            .fontSize(DevTheme.FS_LABEL)
            .fontFamily(DevTheme.MONO_FONT)
            .fontColor(DevTheme.TEXT_SECONDARY)
            .height(TRAILING_HEIGHT)
        } else {
          DevChip({ text: '未安装', tone: 'neutral', mono: false })
        }
      } else if (this.brewVer !== '') {
        Text(this.brewVer)
          .fontSize(DevTheme.FS_LABEL)
          .fontFamily(DevTheme.MONO_FONT)
          .fontColor(DevTheme.TEXT_SECONDARY)
          .height(TRAILING_HEIGHT)
      } else {
        // 与 Conan 那一行一致：没安装就写「未安装」
        DevChip({ text: '未安装', tone: 'neutral', mono: false })
      }
      DevBtn({
        text: (page === 'conan' && this.conanVer === '') || (page === 'brew' && this.brewVer === '')
          ? '前往安装' : '打开',
        buttonSize: 'mini',
        plain: true,
        onTap: () => {
          this.openPage(page);
        },
      })
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  /** 步骤序号 */
  @Builder
  stepNo(n: number) {
    Text(`${n}`)
      .fontSize(DevTheme.FS_LABEL)
      .fontColor(DevTheme.TEXT_SECONDARY)
      .width(18)
      .height(18)
      .borderRadius(9)
      .backgroundColor(DevTheme.BG_MUTED)
      .textAlign(TextAlign.Center)
  }

  @Builder
  stepText(text: string) {
    Text(text)
      .fontSize(DevTheme.FS_BODY)
      .fontColor(DevTheme.TEXT_SECONDARY)
      .layoutWeight(1)
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        DevPageHeader({ title: 'C / C++', subtitle: '工具链 · 包管理', showDivider: false })
          .margin({ bottom: 12 })

        // ── 工具链 ──
        DevCard({ title: '工具链', subtitle: '', accent: '', pad: 12 }) {
          Column({ space: 2 }) {
            ForEach(this.rows, (r: CppToolRow) => {
              this.toolRow(r)
            }, (r: CppToolRow) => `${r.name}_${r.version}`)

            if (!this.probing && this.busyPkg === '' && this.toolchainHint() !== '') {
              Text(this.toolchainHint())
                .fontSize(DevTheme.FS_CAPTION)
                .fontColor(DevTheme.TEXT_TERTIARY)
                .width('100%')
                .padding({ top: 6, left: 10, right: 10 })
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }

        // ── 包管理 ──
        DevCard({ title: '包管理', subtitle: '', accent: '', pad: 12 }) {
          Column({ space: 2 }) {
            this.pkgRow('Conan', 'C / C++ 包管理器', 'conan')
            this.pkgRow('HarmonyBrew', '鸿蒙版 Homebrew', 'brew')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }

        // ── 快速开始 ──
        DevCard({ title: '快速开始', subtitle: '', accent: '', pad: 12 }) {
          Column({ space: 6 }) {
            Row({ space: 10 }) {
              this.stepNo(1)
              this.stepText('安装命令行工具（clang、CMake、Ninja）')
              if (!this.probing && this.busyPkg === '') {
                if (this.cltReady()) {
                  DevChip({ text: '已安装', tone: 'success', mono: false })
                } else {
                  DevBtn({
                    text: '安装',
                    buttonSize: 'mini',
                    onTap: () => {
                      this.install(CLT);
                    },
                  })
                }
              }
            }
            .width('100%')
            .height(TRAILING_HEIGHT)
            .alignItems(VerticalAlign.Center)

            Row({ space: 10 }) {
              this.stepNo(2)
              this.stepText('新开终端，确认版本')
            }
            .width('100%')
            .height(TRAILING_HEIGHT)
            .alignItems(VerticalAlign.Center)
            DevCmdLine({ cmd: 'clang --version', label: '$' })
              .margin({ left: 28 })

            Row({ space: 10 }) {
              this.stepNo(3)
              this.stepText('生成示例代码 hello.cpp，编译并运行')
            }
            .width('100%')
            .height(TRAILING_HEIGHT)
            .alignItems(VerticalAlign.Center)
            DevCmdLine({ cmd: HELLO_CPP_CMD, label: '$' })
              .margin({ left: 28 })
            DevCmdLine({ cmd: 'clang++ hello.cpp -o hello && ./hello', label: '$' })
              .margin({ left: 28 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
      }
      .width('100%')
      .padding({ left: DevTheme.CONTENT_PAD, right: DevTheme.CONTENT_PAD, top: 8, bottom: 32 })
    }
    .scrollBarWidth(DevTheme.SCROLL_BAR_WIDTH)
    .scrollBarColor(DevTheme.SCROLL_BAR_COLOR)
    .width('100%')
    .height('100%')
    .align(Alignment.TopStart)
  }
}
