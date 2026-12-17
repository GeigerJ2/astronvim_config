-- Standalone terminal Mermaid preview for Markdown.
--
-- :MermaidPreview / <Leader>mm renders one ```mermaid fence with the native
-- `mermaid-ascii` binary (no npx/network) into a read-only horizontal scratch
-- split. The diagram is taken from the current buffer contents, so unsaved
-- edits are previewed; the source buffer is never written.
--
-- Block selection uses the Markdown Treesitter parse rather than scanning
-- fence lines, so ``` lines inside another fence's content (e.g. a docs page
-- quoting a fence) are not mistaken for real fences. If the cursor is not in
-- a Mermaid fence, the buffer's only diagram is used; with several, the user
-- is told to move the cursor into one.

local function notify(msg, level) vim.notify("MermaidPreview: " .. msg, level or vim.log.levels.WARN) end

---@return {first: integer, last: integer, source: string}[]? blocks, and an error string on failure
local function mermaid_blocks(buf)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "markdown")
  if not ok then return nil, "no Treesitter parser for markdown (install it, e.g. via :TSInstall markdown)" end
  local ok_parse, tree = pcall(function() return parser:parse()[1] end)
  if not ok_parse or tree == nil then return nil, "failed to parse markdown with Treesitter" end

  local blocks = {}
  local function walk(node)
    if node:type() == "fenced_code_block" then
      local info, content
      for child in node:iter_children() do
        if child:type() == "info_string" then
          info = vim.treesitter.get_node_text(child, buf)
        elseif child:type() == "code_fence_content" then
          content = vim.treesitter.get_node_text(child, buf)
        end
      end
      local lang = info and vim.split(vim.trim(info), "%s+")[1]
      if lang and lang:lower() == "mermaid" then
        local first, _, last = node:range() -- 0-indexed rows, last is exclusive
        table.insert(blocks, { first = first, last = last, source = content or "" })
      end
    end
    for child in node:iter_children() do
      walk(child)
    end
  end
  walk(tree:root())
  return blocks
end

--- Open the rendered output in a read-only horizontal scratch split below the source.
---@param src_buf integer buffer the diagram came from
---@param stdout string mermaid-ascii output
local function open_preview(src_buf, stdout)
  -- Replace any preview already open for this source buffer.
  local open_win = vim.b[src_buf] and vim.b[src_buf].mermaid_preview_win
  if open_win and vim.api.nvim_win_is_valid(open_win) then vim.api.nvim_win_close(open_win, true) end

  local src_win = vim.fn.bufwinid(src_buf)
  if src_win ~= -1 then vim.api.nvim_set_current_win(src_win) end
  vim.cmd "botright split"

  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(win, buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "mermaidpreview"

  local lines = vim.split(stdout, "\n", { plain = true })
  if lines[#lines] == "" then lines[#lines] = nil end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  -- Wide diagrams (~370 cols) need horizontal scrolling, not wrapping.
  vim.wo[win].wrap = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].spell = false
  vim.wo[win].cursorline = false
  local height = math.min(math.max(#lines, 8), math.max(3, math.floor(vim.o.lines * 0.75)))
  vim.api.nvim_win_set_height(win, height)

  if vim.api.nvim_buf_is_valid(src_buf) then vim.b[src_buf].mermaid_preview_win = win end
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if vim.api.nvim_buf_is_valid(src_buf) then vim.b[src_buf].mermaid_preview_win = nil end
    end,
  })
  local close = function()
    if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
  end
  vim.keymap.set("n", "q", close, { buffer = buf, silent = true, desc = "Close Mermaid preview" })

  -- Leave the cursor in the source window so editing can continue.
  if src_win ~= -1 and vim.api.nvim_win_is_valid(src_win) then vim.api.nvim_set_current_win(src_win) end
end

local function mermaid_preview()
  local src_buf = vim.api.nvim_get_current_buf()
  if vim.bo[src_buf].filetype == "mermaidpreview" then
    return -- invoked from inside the preview itself
  end
  if vim.bo[src_buf].filetype ~= "markdown" then
    notify("not a markdown buffer", vim.log.levels.WARN)
    return
  end

  local exe = vim.fn.exepath "mermaid-ascii"
  if exe == "" then
    notify("mermaid-ascii not found on PATH (install it and ensure it is on PATH)", vim.log.levels.ERROR)
    return
  end

  local blocks, err = mermaid_blocks(src_buf)
  if err then
    notify(err, vim.log.levels.ERROR)
    return
  end
  if #blocks == 0 then
    notify "no ```mermaid diagrams in this buffer"
    return
  end

  local cursor_row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local chosen
  for _, block in ipairs(blocks) do
    if cursor_row >= block.first and cursor_row < block.last then
      chosen = block
      break
    end
  end
  if not chosen then
    if #blocks == 1 then
      chosen = blocks[1]
    else
      notify(("%d mermaid diagrams in this buffer; move the cursor into the one to preview"):format(#blocks))
      return
    end
  end
  if vim.trim(chosen.source) == "" then
    notify("the mermaid diagram at line " .. (chosen.first + 1) .. " is empty")
    return
  end

  local input = chosen.source:sub(-1) == "\n" and chosen.source or chosen.source .. "\n"
  vim.system(
    { exe, "-f", "-" },
    { stdin = input, text = true },
    vim.schedule_wrap(function(res)
      if res.code ~= 0 then
        local detail = vim.trim(res.stderr or "")
        notify("mermaid-ascii failed" .. (detail ~= "" and (":\n" .. detail) or ""), vim.log.levels.ERROR)
        return
      end
      if vim.api.nvim_buf_is_valid(src_buf) then open_preview(src_buf, res.stdout or "") end
    end)
  )
end

return {
  name = "mermaid-preview",
  dir = vim.fn.stdpath "config",
  lazy = true,
  cmd = "MermaidPreview",
  keys = {
    {
      "<leader>mm",
      function() vim.cmd.MermaidPreview() end,
      ft = "markdown",
      desc = "Preview Mermaid diagram under cursor",
    },
  },
  config = function()
    vim.api.nvim_create_user_command(
      "MermaidPreview",
      mermaid_preview,
      { desc = "Preview the Mermaid diagram at the cursor (or the buffer's only one) in a split" }
    )
  end,
}
