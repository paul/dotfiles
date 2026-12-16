return {
  { "sindrets/diffview.nvim" },
  {
    dir = vim.fn.stdpath("config") .. "/review.nvim",
    name = "review.nvim",
    build = "cargo build --release --manifest-path dfrn/Cargo.toml",
    cmd = "Review",
    keys = {
      { "<leader>gv", "<cmd>Review<cr>", desc = "Review branch + working tree" },
    },
    opts = {
      backend = "opencode",
      model = "claude-agent/sonnet",
      author = "rando",
    },
  },
  {
    "esmuellert/codediff.nvim",
    cmd = "CodeDiff",
    -- Load the plugin whenever a codediff:// buffer is read (e.g. session
    -- restore), so its BufReadCmd guard + content loader always run before
    -- filetype detection can attach LSP clients to the custom URI scheme.
    event = { "BufReadCmd codediff:///*" },
    opts = {
      highlights = {
        char_brightness = 1.0,
      },
      explorer = {
        view_mode = "tree",
      },
    },
    config = function(_, opts)
      require("codediff").setup(opts)
    end,
  },
}
