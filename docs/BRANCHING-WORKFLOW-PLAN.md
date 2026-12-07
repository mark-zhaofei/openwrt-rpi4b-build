# build.yml 改动方案

以下是相对当前 `.github/workflows/build.yml` 的具体改动，共 5 处。
每处都标注了「为什么必须改」，避免以后被人当成噪音删掉。

标注 **【第一版写错，已修】** 的三处（改动 3 的 `branch=`、改动 4 的运算符、
改动 5 的 `name:`）是自查 GitHub 语法后发现的实质缺陷，不是措辞问题。
保留这些记录，是因为它们都属于「写上去不报错、但语义错了」的类型，
下次很容易再犯。

---

## 改动 1：触发条件 —— 增加 dev 分支与 tag

**现状**

```yaml
on:
  workflow_dispatch:
    inputs: ...
  push:
    branches: [main, master]
    paths:
      - 'config/**'
      - 'files/**'
      - '.github/workflows/build.yml'
```

**改为**

```yaml
on:
  workflow_dispatch:
    inputs: ...            # 保持不变
  push:
    # master 删掉：本仓库默认分支是 main，从来没有 master，
    # 留着只会让以后的人以为存在第二条交付线。
    branches: [main, dev]
    tags: ['fw-*']
    paths:
      - 'config/**'
      - 'files/**'
      - '.github/workflows/build.yml'
```

**这三种过滤器要写在同一节里，不能写两个 `push:`**。YAML 不允许重复 key，
写两个 `push:` 不会报错，但**后一个会静默覆盖前一个**，结果是 tag 能触发、
分支再也不能触发（或反过来）。这类错误在 Actions 里只表现为「怎么不跑了」，
很难查。

**`branches: [main, dev]` 是纯新增，没有它 `dev` 分支根本不会构建**，
计划的第 1 步（推空提交验证 dev 能构建）会直接失败。

**注意：`paths` 对 tag 推送不生效**（此前这段写反了，已按 GitHub 官方文档纠正）。

官方原文（`on.<push|pull_request>.<paths|paths-ignore>` 一节）：

> "Path filters are not evaluated for pushes of tags."

也就是三种过滤器的关系是：

| 组合 | 关系 | 依据 |
| --- | --- | --- |
| `branches` 内部多个模式 | 或（任一命中） | "If at least one path matches a pattern in the `paths` filter, the workflow runs." |
| `branches` 与 `paths` | **与**（都满足才跑） | "…will only run when both filters are satisfied." |
| `tags` 与 `paths` | **`paths` 不参与判断** | "Path filters are not evaluated for pushes of tags." |

所以「同一 commit 先打 rc 再打 stable」这个真实需求**不会**被 `paths` 拦掉，
tag 推送照样会触发构建。之前据此推出的「要先 touch config 才能重打 tag」
是不成立的，那条建议已经删掉。

但**仍然不要为 tag 拆第二个 workflow**：拆开之后就失去「tag 必然对应一次
真实构建」这条约束，反而更容易发出未经构建的 Release。当前这份 workflow
的打 tag 行为已经是正确的，不需要额外机制。

> 顺带一条与这里无关、但容易混淆的差异：`branches` 与 `branches-ignore`
> 不能同时使用（文档：`You cannot use both the branches and branches-ignore
> filters for the same event.`），要排除就用 `!` 前缀。

---

## 改动 2：必改 —— 修复 `inputs.create_release` 在 tag 触发时永远为空的 bug

**现状**

```yaml
- name: Create GitHub Release
  if: ${{ inputs.create_release }}
```

`inputs` 只在 `workflow_dispatch` 时存在。**tag 推送触发时 `inputs.create_release`
恒为空（null/false），意味着现在即便打了 tag 也自动建不了 Release。**

**改为**

```yaml
- name: Create GitHub Release
  if: startsWith(github.ref, 'refs/tags/fw-')
  uses: softprops/action-gh-release@v2
  with:
    tag_name: ${{ github.ref_name }}
    name: ${{ github.ref_name }}
    prerelease: ${{ contains(github.ref_name, '-rc') }}
    generate_release_notes: false
    files: artifacts/*
```

`prerelease` 由 tag 名里是否含 `-rc` 自动判断，不依赖人工记忆。

若仍需保留手动触发建 Release 的能力，用 `||`：

```yaml
  if: ${{ startsWith(github.ref, 'refs/tags/fw-') || inputs.create_release }}
```

---

## 改动 3：构建身份注入 —— 生成 /etc/firmware-version

**位置**：在 `Inject rootfs overlay and SSH key` 步骤中追加（该步骤已经在
`openwrt/files/` 下操作，时机正好）。

```yaml
- name: Inject rootfs overlay and SSH key
  env:
    SSH_PUBLIC_KEY: ${{ vars.SSH_PUBLIC_KEY }}
    # 必须用独立变量区分「这次构建是从哪个 ref 来的」：
    #   branch push -> GITHUB_REF_TYPE=branch, GITHUB_REF_NAME=main|dev
    #   tag push    -> GITHUB_REF_TYPE=tag,    GITHUB_REF_NAME=fw-stable-...
    # 直接把 GITHUB_REF_NAME 写进 branch= 是错的（tag 事件下它是 tag 名），
    # 第一版就是这么写的，已改。
    REF_TYPE: ${{ github.ref_type }}
    REF_NAME: ${{ github.ref_name }}
  run: |
    mkdir -p openwrt/files
    cp -a build-repo/files/. openwrt/files/

    # ---- build provenance: makes the image traceable to a commit/tag ----
    # verify.sh item 6.2 fails without this file, so the tag scheme would
    # degrade into a repo-side marker with no link to the actual firmware.
    if [ "$REF_TYPE" = "tag" ]; then
      THE_TAG="$REF_NAME"
      THE_BRANCH="(detached@$REF_NAME)"
    else
      THE_TAG="none"
      THE_BRANCH="$REF_NAME"
    fi
    {
      echo "tag=$THE_TAG"
      echo "commit=$GITHUB_SHA"
      echo "build_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      echo "openwrt_ref=${{ inputs.openwrt_ref || 'v24.10.8' }}"
      echo "run_number=$GITHUB_RUN_NUMBER"
      echo "branch=$THE_BRANCH"
      echo "run_id=$GITHUB_RUN_ID"
    } > openwrt/files/etc/firmware-version

    if [ -n "$SSH_PUBLIC_KEY" ]; then
      ...unchanged...
    fi
```

**为什么在 CI 里生成**：commit sha 只有 CI 知道。本地构建时单独跑 `make`
无法写入正确的 sha。放进 `files/etc/` 会被 OpenWrt 的 overlay 机制复制进
rootfs，无需额外打包逻辑。

**注意 verify.sh 6.2 的放宽**：它现在的判据是「tag 或 commit 有一个非空就
PASS」。这在本改动落地后是合理的 —— 分支构建时 `tag=none` 但 `commit` 有值，
仍然可溯源。但**打 stable tag 后必须人工确认 `tag=` 不是 `none`**，这条不进
脚本（脚本无法区分「分支构建」和「tag 构建但没写进去」），写进 tag 前的
检查清单里。

---

## 改动 4：产物保留期按分支区分

**现状**

```yaml
- name: Upload artifacts
  uses: actions/upload-artifact@v4
  with:
    name: openwrt-rpi4b-${{ inputs.openwrt_ref || 'v24.10.8' }}
    path: artifacts/*
    if-no-files-found: error
    retention-days: 30
```

**改为**

```yaml
- name: Upload artifacts
  uses: actions/upload-artifact@v4
  with:
    # 产物名带 ref + run_number：否则 dev 与 main 的产物同名，下载时分不清
    # 是哪个分支、第几次跑的。
    #
    # 这不是理论担忧，是当前仓库的实际状态。2026-12-07 查 artifacts 列表：
    #   5 份成功产物全部叫 openwrt-rpi4b-v24.10.8（93.8MB/75.5MB 混杂），
    #   分别属于 run 47515942594 / 47503827821 / 47493056892 / 47486679070 /
    #   47476627092，head 分别是 d71162b9 / 1ff6b16b / a7ee6a0a / f7e72d97 /
    #   82fc34d7 —— 光看名字完全不知道哪份是哪次构建的。
    # GitHub 按 run 隔离产物，所以没有互相覆盖；但"从列表里挑对的包"这件事
    # 现在做不到，只能逐份点进去看 run 号。
    name: openwrt-rpi4b-${{ github.ref_name }}-${{ github.run_number }}
    path: artifacts/*
    if-no-files-found: error
    retention-days: ${{ (startsWith(github.ref, 'refs/tags/') || github.ref_name == 'main') && 30 || 7 }}
```

**这里有一个必须注意的运算符坑（第一版写错，已改）**：

```
错: startsWith(github.ref, 'refs/tags/') || github.ref_name == 'main' && 30 || 7
```

GitHub Actions 表达式里 `&&` 优先级高于 `||`，上面会被解析成

```
startsWith(...) || (ref_name == 'main' && 30) || 7
```

于是 tag 触发时结果为布尔 `true`（不是 30），`retention-days: true` 不是合法
输入。**必须用括号把两个条件先合成一个布尔**：

```
对: (startsWith(...) || ref_name == 'main') && 30 || 7
```

这次两个条件都为真才走到 `&& 30`，否则落到 `|| 7`。

**另一条路（更省心）**：直接写 `retention-days: 30`，dev 的产物靠定时清理
workflow 回收。**二选一，不要都做** —— 两种机制同时在，出现「dev 产物保留
30 天」时会不知道是哪边生效。

---

## 改动 5：用 `run-name` 区分 dev / main / tag 构建

**现状** `name: Build OpenWRT · Raspberry Pi 4B`

**改为**

```yaml
name: Build OpenWRT · Raspberry Pi 4B          # 保持字面量，不加表达式
run-name: ${{ github.ref_name }} · #${{ github.run_number }} · ${{ github.event_name }}
```

**这是一个真实缺陷，第一版写错**：第一版建议改成

```yaml
name: Build OpenWRT · RPi 4B · ${{ github.ref_name }}   # ❌ 无效
```

顶层 `name:` **不支持表达式**。GitHub 文档只对 `run-name` 写明
"This value can include expressions and can reference the `github` and
`inputs` contexts."；`name` 那一节只有「显示在 Actions 标签页、省略则显示
文件路径」，没有表达式能力。写上去不会报错，但会把字面量
`${{ github.ref_name }}` 原样显示成 workflow 名。

正确分工：

| 键 | 作用 | 是否支持表达式 |
| --- | --- | --- |
| `name` | Actions 列表里的**工作流**分组名，同一 workflow 的所有 run 共用 | 不支持 |
| `run-name` | 单次 **run** 的标题 | 支持（`github`、`inputs`） |

所以 `name` 保持稳定（否则 Actions 侧栏会出现多个「不同名字」的工作流分组，
历史 run 全被割裂），用 `run-name` 承担区分职责。

---

## 落地顺序（每步可独立回退）

| 步骤 | 内容 | 验证方式 | 状态 |
| --- | --- | --- | --- |
| 0 | 等 run 33 出包并刷板，`verify.sh` 拿到基线 | 当前基线未知，先拿到再动 workflow | **已完成** |
| 1 | 建 dev 分支，推空提交触发一次构建 | Actions 里同时出现 main 与 dev 两个 run | 待做 |
| 2 | 改改动 2（Release 触发 bug） | 打一个 `fw-rc-*` 测 tag，确认自动建 Release | 待做 |
| 3 | 改改动 3（firmware-version） | 构建后刷板，`cat /etc/firmware-version`，再跑 verify.sh | 待做 |
| 4 | 改改动 4、5（保留期、run-name） | 观察 dev 产物保留期与 run 标题 | 待做 |
| 5 | 文档定稿，打第一个 `fw-stable-v24.10.8-1` | verify.sh 退出码 0/3 | 待做 |

### 第 0 步的结论（2026-12-07 实测）

run 33（`PARTSIZE=512` 第一版）已出包并刷板，基线拿到：

```
16 pass, 1 fail, 0 warn  ->  exit 2
唯一 FAIL: 6.2 firmware-version（预期，改动 3 未落地）
```

PARTSIZE 的实证：`mmcblk0p2` 从 212992 扇区变 1048576，`/overlay` 从 80.1 M
变 413.7 M。详见 `docs/PARTITION.md`。

**为什么第 0 步必须是「先拿基线」**：现在连「当前 main 能出包吗」都还没有
实证。如果在未知基线上叠加 workflow 改动，出问题时无法区分是基线本来就坏、
还是改动引入的。run 33 是第一份带 `PARTSIZE=512` 的基线证据。

**不要一次性全推**：改动 3 影响 rootfs 内容，改动 2 影响 Release 创建，
混在一次提交里出问题时无法定位是哪处导致的。

**每步都推 `main` 的意义**：`paths` 只认 `config/**`、`files/**` 和
workflow 自身，所以纯 `docs/**` 与 `scripts/**` 提交不会触发构建。

### ⚠️ 实测：`cancel-in-progress` 是真的会杀掉在跑的 run

上面这句"不会顶掉在跑的 run"只对 `docs/**` 和 `scripts/**` 成立。
**`files/**` 和 `config/**` 会顶掉**，而且证据很硬：

```
推送 52f9b521 (config+files)  -> run 34 开始
推送 d870bb70 (files/banner)  -> run 35 排队，run 34 被杀
```

run 34 的 job 明细里，`10. Build firmware` 的 conclusion 是 **cancelled**，
之后 12/13（Collect/Upload artifacts）全是 skipped —— 也就是说跑了 6 分钟、
刚进入编译就被掐断，白烧一次。

两个容易误判的现象：

1. **API 的 `status` 字段滞后**。run 34 的 job 已经 `cancelled` 了，顶层
   `status` 还显示 `in_progress` 好几分钟。判断是否真被杀，要看
   `runs/{id}/jobs` 里 step 的 `conclusion`，不要信顶层 `status`。
2. **被杀不等于不用重跑**。后续那个 run（这里是 run 35）会带着完整历史提交
   重新构建，所以产物不会缺东西，但**时间成本**已经付了。

**操作纪律**：改 `config/**` 或 `files/**` 之前，先把所有要改的文件改完、
一起提交；不要改一个推一个。本次就犯了这条 —— 先推了三个文件（触发 run 34），
修正 banner 空行时又推一次（触发 run 35 并杀掉 run 34）。正确做法是
把 banner 空行修正合并进 `52f9b521`。
