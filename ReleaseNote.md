## version 2.0.1(2026-12-09)
- 新增「C / C++」页面：检测 clang / clang++、CMake、Ninja、Make，缺少时可直接安装，并提供 Conan、HarmonyBrew 的快速开始指引
- 编译器检测：按固定顺序查找命令行工具中的 clang，对真实位置做预处理检查；总览页、C / C++ 页、Conan 页与反馈表单共用同一结果；自动清理早期安装清单留下的失效 clang 链接
- Conan：默认 profile 按命令名引用编译器（clang / clang++），有 Ninja 时以 Ninja 为 CMake 生成器；旧配置自动修正并留备份
- Homebrew：应用与终端使用同一个 brew 入口，修复终端中安装的软件包在 DevBox 内不可见的问题，旧目录下的软件包自动合并；brew 终端环境统一由 DevBox 管理，托管块内只保留官方 eval 行
- 环境变量页重做：PATH 与多值变量按生效顺序逐项显示，支持添加、上移、下移、删除；变量可新增、修改、删除和调整先后，并标注来源
- 「brew 优先」开关：关闭时只保存偏好、不改写 ~/.zshrc；打开时 HarmonyBrew 固定排在最前
- 配置文件写入：未改动的行逐字保留，保存前核对磁盘内容并留备份；托管块合并写入，卸载时只移除对应工具的行；界面进程与托盘进程的写入互斥
- 安装与卸载：安装完成即登记；卸载按安装协议执行，并清理命令链接、空目录与 ~/.zshrc 中对应的行；卸载和切换版本不依赖网络
- 经 MCP 安装、卸载、切换后，已打开的页面自动刷新
- 任务队列：排队中的任务可移出；安装、切换、卸载统一收尾；取消下载同时删除已下载的部分
- MCP：任务执行期间返回忙碌状态；同一操作重复提交只确认一次，确认过期后不再执行；请求与响应按 UTF-8 字节处理；服务启动失败时开关回到关闭并提示原因
- 通用工具页：修复「PATH 未链接」误报；未安装的工具在「已装版本」「PATH」两栏显示「—」
- 反馈表单按接口返回结果显示 Issue 链接或失败原因；Conan 安装前的编译器检查与反馈的环境信息收集改为后台执行
- 「关于」页显示应用版本号，增加官网、社区主页与项目地址入口
- 文档同步更新：产品需求文档、架构设计、UI 设计规范、安装协议与制品规范

## version 2.0.0(2026-11-16)
- 产品重构：从命令工具箱全面升级为鸿蒙 PC 开发环境管理工具
- 语言运行时管理：Python / Java / Rust / Node.js / Lua / Perl / Go / PHP 安装、版本切换、多版本共存
- 通用工具：60+ 鸿蒙化开发工具一键安装（Git、CMake、Ninja 等）
- 包管理器：HarmonyBrew（鸿蒙版 Homebrew）与 Conan（C/C++ 组件库）双引擎
- 环境变量：多配置文件管理、托管块保护、实时生效
- MCP 服务器：内置 AI 工具接口（47 个工具，JSON-RPC 协议），支持 AI 助手直接管理开发环境
- 全新 UI：深浅双主题、brew 风格 master-detail 布局、键盘导航与无障碍支持
- 真机自动化测试框架、开源协议木兰 PSL-2.0、社区公开反馈通道

## version 1.0.4(2026-4-10)
- 新增命令：
 
	|  |  |  |  |  |  |
	|--|--|--|--|--|--|
	|patchelf|pkg-config|strip|gettext|strings|msgcat|
	|msgfilter|msggrep|size|msguniq|printf_gettext|recode-sr-latin|
	|envsubst|gettext.sh|msgattrib|msgcmp|msgconv|msgexec|
	|msgfmt|msgcomm|msgen|readelf|msgunfmt|ngettext|
	|printf_ngettext|xgettext|gawk|awk|gawkbug|crew-mvdir|
  	|addr2line|as|ar|c++filt|elfedit|ld|
	|nm|objcopy|objdump|ranlib|unrar|
- 修复文本内容复制到应用外失败的问题
- 更新sdk

## version 1.0.3(2026-2-11)
- 新增命令：

	|   |   |   |   | 
	|--|--|--|--|
	|idn2  | zma |sexp-conv| xz|
	|6tunnel|zmadec|unxz      |   xzcat|
	|lzcat   |    nettle-hash   | unlzma    |   xzdec|
	|lzmainfo|
- 更新命令
    修复groff不可用问题
    修复bzip2的不合理依赖
- 更新sdk
- 新增 cli 命令：推出基于 Cangjie Agent DSL 与 Cangjie Magic 构建的 AI 命令行助手，支持智能对话、代码生成、文档检索等核心功能，全面提升开发效率与交互体验。


## version 1.0.2(2025-12-27)
- 新增命令：
  |   |   |   |   | 
  |--|--|--|--|
  |tree   | hnpcli  |  cflow  |  bison|
- 更新命令
    hdc 升级5.1.0版本，修复无线连接依赖usb的不合理依赖
- 更新图标
- 优化手册及开源声明架构
- 增加 bash 解释器
- 更新llvm，增加编译签名功能


## version 1.0.1(2025-12-05)
- 新增命令：

|  |  |  |  |  |  |  |  |
|--|--|--|--|--|--|--|--|
|amdgpu-arch|clang-21|clang-sycl-linker|h2ph|lldb-argdumper|llvm-objdump|offload-arch|post-grohtml|
|scan-build-py|analyze-build|clang-check|cmake|h2xs|lldb-dap|llvm-pdbutil|perl|
|autoconf|clang-cl|corelist|hmaptool|lldb-instr|llvm-profdata|perl5.42.0|prove|
|autoheader|clang-cpp|cpack|ifnames|lldb-server|llvm-profgen|perlbug|ptar|
|autom4te|clang-extdef-mapping|cpan|instmodsh|llvm-ar|llvm-ranlib|perldoc|ptardiff|
|autoreconf|clang-format|ctest|intercept-build|llvm-cov|llvm-rc|perlivp|ptargrep|
|autoscan|clang-installapi|diagtool|irb|llvm-cxxfilt|llvm-readobj|perlthanks|racc|
|autoupdate|clang-linker-wrapper|egrep|json_pp|llvm-dlltool|llvm-size|piconv|rake|
|binary-sign-tool|clang-nvlink-wrapper|enc2xs|ld.lld|llvm-dwp|llvm-strings|pl2pm|rbs|
|bundle|clang-offload-bundler|encguess|ld64.lld|llvm-lib|llvm-strip|pod2html|rdbg|
|bundler|clang-offload-packager|erb|libnetcfg|llvm-mca|llvm-symbolizer|pod2man|rdoc|
|busybox|clang-refactor|gem|lld|llvm-ml|ninja|pod2text|ri|
|clang|clang-repl|git-clang-format|lld-link|llvm-nm|nvim|pod2usage|ruby|
|clang++|clang-scan-deps|grep|lldb|llvm-objcopy|nvptx-arch|podchecker|scan-build|
|pre-grohtml|scan-view|shasum|splain|streamzip|syntax_suggest|typeprof|wasm-ld|
|xmlwf|xsubpp|hdc|gdb|

- 新增命令手册功能，支持命令字和功能字查询
- 增加软件帮助页，包含软件信息、开源声明、隐私协议等
- 删除mini终端功能
- 优化图形界面样式
- 增加鸿蒙SDK安装方式


## version 1.0.0(2025-11-07)
- 新增命令：
	 |  |  |  |  |  |  |  |  | 
     |--|--|--|--|--|--|--|--|
	 |arp |diff |flex |grn |gzexe |m4 |refer |unexpand |
	 |bc |diff3 |fold |grodvi |hexdump |make |script |updatedb |
	 |bzip2 |dig |frcode |groff |host |mpstat |soelim |whereis |
	 |bzless |eqn |getopt |grolbp |iostat |nslookup |stty |xmlcatalog|
	 |colrm |fgrep |gperf |grops |less |pic |tbl |xmllint|
	 |column |find |gprof |grotty |locate |preconv |troff |xsltproc|
	|zcmp|zdiff|zipdetails|
- 新增迷你记事本、时间戳工具、Unicode转换工具、二维码生成器、系统资源查看器、进制转换工具、迷你终端