# build.yml 改动方案（草案，待 run 32 结束后落地）

以下是相对当前 `.github/workflows/build.yml` 的具体改动，共 5 处。
每处都标注了「为什么必须改」，避免以后被人当成噪音删掉。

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

**注意**：`paths` 过滤器对 tag 推送同样生效。如果希望「只要是 fw-* tag 就构建，
不管改了哪些文件」，需要拆成两个 workflow 或在 tag job 中用
`if: startsWith(github.ref, 'refs/tags/fw-')` 绕过。简化做法：tag 推送时
通常伴随 config 变更，`paths` 不会误拦；但打「重打同一 commit」的 tag 时会被拦。
**建议**：保持 `paths`，并在文档里说明「重打 tag 前先 touch config/diffconfig」。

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
  run: |
    mkdir -p openwrt/files
    cp -a build-repo/files/. openwrt/files/

    # ---- build provenance: makes the image traceable to a commit/tag ----
    # verify.sh item 6.2 fails without this file, so the tag scheme would
    # degrade into a repo-side marker with no link to the actual firmware.
    {
      echo "tag=${GITHUB_REF_NAME}"
      echo "commit=${GITHUB_SHA}"
      echo "build_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      echo "openwrt_ref=${{ inputs.openwrt_ref || 'v24.10.8' }}"
      echo "run_number=${GITHUB_RUN_NUMBER}"
      echo "branch=${GITHUB_REF_NAME}"
    } > openwrt/files/etc/firmware-version

    if [ -n "$SSH_PUBLIC_KEY" ]; then
      ...unchanged...
    fi
```

**为什么必须在 CI 里生成**：commit sha 只有 CI 知道。本地构建时单独跑
`make` 无法写入正确的 sha。放进 `files/etc/` 会被 OpenWrt 的 overlay 机制
复制进 rootfs，无需额外打包逻辑。

**注意**：`GITHUB_REF_NAME` 在 tag 触发时是 tag 名，在分支触发时是分支名。
这正是想要的语义。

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
    name: openwrt-rpi4b-${{ github.ref_name }}-${{ github.run_number }}
    path: artifacts/*
    if-no-files-found: error
    # dev 分支的试错产物没有长期价值，7 天足够；main/tag 保留 30 天。
    # 用表达式而不是两段步骤，避免产物上传逻辑分叉。
    retention-days: ${{ startsWith(github.ref, 'refs/tags/') || github.ref_name == 'main' && 30 || 7 }}
```

**注意优先级**：GitHub Actions 表达式里 `&&` / `||` 的求值顺序容易出错，
上面这行在 tag/main 时给 30、其它（dev）给 7。若觉得表达式晦涩，可改成：

```yaml
    retention-days: 30
```

并在 dev 分支上用定时清理 workflow 回收，逻辑更直白。**二选一，不要都做。**

---

## 改动 5：workflow 名称反映分支

**现状** `name: Build OpenWRT · Raspberry Pi 4B`

**改为**（让 Actions 列表一眼能分出 dev / main / tag 构建）

```yaml
name: Build OpenWRT · RPi 4B · ${{ github.ref_name }}
```

---

## 落地顺序（每步可独立回退）

| 步骤 | 内容 | 验证方式 |
| --- | --- | --- |
| 1 | 建 dev 分支，推空提交触发一次构建 | Actions 里出现 2 个 run（main + dev） |
| 2 | 改改动 2（Release 触发 bug） | 打一个 `fw-rc-*` 测 tag，确认自动建 Release |
| 3 | 改改动 3（firmware-version） | 构建后刷板，`cat /etc/firmware-version`，再跑 verify.sh |
| 4 | 改改动 4、5（保留期、名称） | 观察 dev 产物是否 7 天 |
| 5 | 文档定稿，打第一个 `fw-stable-v24.10.8-1` | verify.sh 退出码 0/3 |

**不要一次性全推**：改动 3 影响 rootfs 内容，改动 2 影响 Release 创建，
混在一次提交里出问题时无法定位是哪处导致的。
