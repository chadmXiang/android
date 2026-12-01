-- 把 ```mermaid 代码块输出为 <pre class="mermaid">源码</pre>，
-- 避免 Pandoc 语法高亮（新版 skylighting 识别 mermaid）把源码拆成 <span>。
local function escape(s)
  return (s:gsub('&', '&amp;'):gsub('<', '&lt;'):gsub('>', '&gt;'))
end

function CodeBlock(el)
  if el.classes:includes('mermaid') then
    return pandoc.RawBlock('html', '<pre class="mermaid">' .. escape(el.text) .. '</pre>')
  end
end
