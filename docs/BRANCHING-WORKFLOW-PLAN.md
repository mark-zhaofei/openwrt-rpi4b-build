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
    branches: [main, dev]  # dev 也构建，但产物策略不同
    paths:
      - 'config/**'
      - 'files/**'
      - '.github/workflows/build.yml'
  push:
    tags: ['fw-*']         # 注意: YAML 里两个 push 要合并成一个
```

正确的合并写法（YAML 不允许重复 key）：

```yaml
on:
  workflow_dispatch:
    inputs: ...
  push:
    branches: [main, dev]
    tags: ['fw-*']
    paths:
      - 'config/**'
      - 'files/**'
      - '.github/workflows/build.yml'
```

**注意**：`paths` 过滤器对 **tag 推送同样生效**（GitHub 文档明确说明，
`push` 的 `branches`/`tags` 与 `paths` 是求与的关系）。后果只有一种：

- 从「改了 `config/**` 的新 commit」打 tag → `paths` 命中 → 正常构建 ✅
- 给「同一个已构建过的 commit」再打第二个 tag（例如先打 rc 再打 stable）
  → `paths` 不命中 → **不会构建** ❌

第二种情况是真实需求（同一 commit 先 rc 后 stable），但**正确做法不是绕过
构建，而是不要重新构建**：那个 commit 的产物已经在 Artifact 里，直接用
Release 关联即可：

```sh
gh release create fw-stable-v24.10.8-1 --prerelease=false \
  --notes "verified: $(cat verify-result.txt)" \
  --target <已构建过的 commit sha>
```

所以**保持 `paths` 不变，不要为 tag 拆第二个 workflow**。拆两个 workflow 会
失去「tag 必然对应一次真实构建」这条约束，反而更容易发出未经构建的 Release。
本节保留这个结论，是为了避免以后有人看到「tag 没触发构建」就去改 `paths`。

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

| 步骤 | 内容 | 验证方式 |
| --- | --- | --- |
| 0 | 等 run 33 出包并刷板，`verify.sh` 拿到基线 | 当前基线未知，先拿到再动 workflow |
| 1 | 建 dev 分支，推空提交触发一次构建 | Actions 里同时出现 main 与 dev 两个 run |
| 2 | 改改动 2（Release 触发 bug） | 打一个 `fw-rc-*` 测 tag，确认自动建 Release |
| 3 | 改改动 3（firmware-version） | 构建后刷板，`cat /etc/firmware-version`，再跑 verify.sh |
| 4 | 改改动 4、5（保留期、run-name） | 观察 dev 产物保留期与 run 标题 |
| 5 | 文档定稿，打第一个 `fw-stable-v24.10.8-1` | verify.sh 退出码 0/3 |

**为什么第 0 步必须是「先拿基线」**：现在连「当前 main 能出包吗」都还没有
实证。如果在未知基线上叠加 workflow 改动，出问题时无法区分是基线本来就坏、
还是改动引入的。run 33 是第一份带 `PARTSIZE=512` 的基线证据。

**不要一次性全推**：改动 3 影响 rootfs 内容，改动 2 影响 Release 创建，
混在一次提交里出问题时无法定位是哪处导致的。

**每步都推 `main` 的意义**：`paths` 只认 `config/**`、`files/**` 和
workflow 自身，所以纯 `docs/**` 提交不会触发构建（也不会顶掉在跑的 run）。
改 workflow 会触发一次完整构建 —— 这正合适，因为 workflow 改动只能在
真实构建里验证。
