if vim.g.loaded_review_nvim then
  return
end
vim.g.loaded_review_nvim = true

vim.api.nvim_create_user_command("Review", function(cmd)
  require("review").open(cmd.fargs)
end, {
  nargs = "*",
  desc = "Review a range, or the branch and working tree against the default branch",
  complete = function(lead)
    local refs = vim.fn.systemlist({ "git", "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes" })
    return vim.tbl_filter(function(r)
      return vim.startswith(r, lead)
    end, refs)
  end,
})
