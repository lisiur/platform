# 交付形态与 tree 指纹

任务分支交付与合并收口的形态约定，全部可用只读 git 命令核验，不依赖任何平台工具。

## 交付形态：相对基线恰好一条 commit

- 任务分支交付时压成单 commit（squash / rebase 只改历史、不改内容）；合并方只做校验 + 快进合并，**不代改历史**。
- 形态三查，任一不过即退回重交（只整形、不改内容，已有评审/验收结论仍然有效）：

```bash
git rev-list --count origin/main..<branch>        # 必须 == 1
git merge-base --is-ancestor origin/main <branch> # 必须为真（基于最新基线）
git rev-parse <branch>                            # 必须等于交付记录里的 commit
```

## tree 是内容指纹：验收凭证的有效期按 tree 判

- `git rev-parse <branch>^{tree}` 在压平 / rebase 前后**不变**（历史变了、内容没变），而 tip 必变。
- 「验收之后内容有没有被改」因此只看 tree：
  - tree 相同 ⇒ 此前的评审 / 人工验收凭证继续有效，只需更新交付记录里的 tip；
  - tree 不同 ⇒ 凭证失效，内容回评审。
- 快进合并后，`origin/main` 的 tree 必须与验收记录里的 tree 一致——这是「合并进去的就是验收过的那份内容」的唯一凭证锚点。
