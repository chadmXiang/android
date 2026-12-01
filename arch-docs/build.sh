#!/usr/bin/env bash
# 把 docs/ 下的 Markdown 渲染成 site/ 下的离线 HTML，并生成按目录分组的首页 site/index.html。
#
#   ./build.sh                     全量重建（先清空 site/）
#   ./build.sh docs/study/01_x.md  只渲染指定文件（可多个），然后刷新首页；
#                                  docs/ 里已删除的文档会同时从首页和 site/ 中移除
#
# 目录即分类：docs/*.md → 架构文档，docs/study/*.md → 学习笔记，其它子目录以目录名作分类。
# 全程离线：Mermaid 使用 vendor/mermaid.min.js，不依赖任何 CDN。
set -euo pipefail

ORIG_PWD=$PWD
cd "$(dirname "$0")"
ROOT=$(pwd -P)

command -v pandoc >/dev/null || { echo "未找到 pandoc：brew install pandoc / winget install pandoc" >&2; exit 1; }
[ -f vendor/mermaid.min.js ] || { echo "缺少 vendor/mermaid.min.js" >&2; exit 1; }

TPL=templates/arch.html
ITEM_TPL=templates/index-item.md
FILTER=templates/mermaid.lua
IDX=site/.index   # 每篇文档一条索引缓存：增量构建只重渲染改动的文档，首页由全部缓存拼出

# pandoc ≥ 3.8 用 --syntax-highlighting，旧版本用 --highlight-style
if pandoc --help | grep -q -- '--syntax-highlighting'; then
  HL=--syntax-highlighting=pygments
else
  HL=--highlight-style=pygments
fi

# 目录 → "排序键<TAB>分类名"。新增分类：在 docs/ 下建子目录，并在这里加一行
category() {
  case "$1" in
    .)     printf '1\t架构文档' ;;
    study) printf '2\t学习笔记' ;;
    *)     printf '9\t%s' "$1" ;;
  esac
}

# 图片、draw.io 导出的 svg 等非 md 文件按原目录结构复制；vendor/ 复制到站点根
sync_static() {
  rsync -a --exclude='*.md' --exclude='.DS_Store' docs/ site/
  rsync -a vendor/ site/vendor/
}

# 渲染一篇文档，$1 为相对 docs/ 的路径，例如 study/01_x.md
render() {
  local rel=$1 dir root
  dir=$(dirname "$rel")
  root=""
  [ "$dir" = . ] || root="$(printf '%s' "$dir" | sed 's|[^/][^/]*|..|g')/"
  mkdir -p "site/$dir" "$IDX"

  pandoc "docs/$rel" -o "site/${rel%.md}.html" --lua-filter="$FILTER" \
    --template="$TPL" --standalone --number-sections "$HL" -V root="$root"

  # 索引行：排序键 / 分类 / 源路径 / 日期 / 列表项 markdown（后两列来自 index-item.md）
  {
    category "$dir"
    printf '\t%s\t' "$rel"
    pandoc "docs/$rel" -t markdown --wrap=none --template="$ITEM_TPL" -V file="${rel%.md}.html"
  } > "$IDX/$(printf '%s' "$rel" | sed 's|/|__|g').item"
  echo "✔ $rel"
}

# 参数路径（相对调用者当前目录或绝对路径）→ 相对 docs/ 的路径
to_rel() {
  local f=$1 abs
  case "$f" in /*) ;; *) f="$ORIG_PWD/$f" ;; esac
  [ -f "$f" ] || { echo "文件不存在：$1" >&2; return 1; }
  abs="$(cd "$(dirname "$f")" && pwd -P)/$(basename "$f")"
  case "$abs" in
    "$ROOT"/docs/*.md) printf '%s' "${abs#"$ROOT"/docs/}" ;;
    *) echo "不是 docs/ 下的 .md 文件：$1" >&2; return 1 ;;
  esac
}

if [ $# -eq 0 ] || [ ! -d "$IDX" ]; then
  [ $# -eq 0 ] || echo "site/ 尚未全量构建过，改为全量构建"
  rm -rf site
  mkdir -p site
  sync_static
  while IFS= read -r f; do
    render "${f#docs/}"
  done < <(find docs -type f -name '*.md' | sort)
else
  rels=()
  for f in "$@"; do rels+=("$(to_rel "$f")"); done
  sync_static
  for rel in "${rels[@]}"; do render "$rel"; done
  # 源文件已删除的文档：移除索引缓存和生成的 HTML
  for item in "$IDX"/*.item; do
    rel=$(cut -f3 "$item")
    [ -f "docs/$rel" ] || { rm -f "$item" "site/${rel%.md}.html"; echo "✘ 已移除 $rel"; }
  done
fi
find site -mindepth 1 -type d -empty -delete   # 删文档或空的 docs 子目录留下的空目录

items=("$IDX"/*.item)
[ -e "${items[0]}" ] || { echo "docs/ 下没有 .md 文件" >&2; exit 1; }

INDEX=$(mktemp)
trap 'rm -f "$INDEX"' EXIT
# 先按分类；学习笔记按文件名升序（01、02、03…），其它分类按日期倒序。
# 临时追加排序列，保留原索引缓存格式；每个分类一个一级标题。
awk -F'\t' 'BEGIN { OFS = "\t" }
  { print $1, ($3 ~ /^study\// ? $3 : ""), $4, $0 }' "${items[@]}" |
  sort -t $'\t' -k1,1n -k2,2 -k3,3r | cut -f4- | awk -F'\t' '
  $2 != group { if (group != "") print ":::\n"; print "# " $2 "\n\n::: doc-list"; group = $2 }
  { line = $5; for (i = 6; i <= NF; i++) line = line "\t" $i; print line }
  END { if (group != "") print ":::" }' > "$INDEX"

pandoc "$INDEX" -f markdown -o site/index.html --template="$TPL" --standalone \
  --metadata title="我的文档" --metadata summary="共 ${#items[@]} 篇"
echo "完成 → site/index.html"
