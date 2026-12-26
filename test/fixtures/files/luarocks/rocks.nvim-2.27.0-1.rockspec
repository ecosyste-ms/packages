local git_ref = 'v2.27.0'
local modrev = '2.27.0'
local specrev = '1'
local repo_url = 'https://github.com/nvim-neorocks/rocks.nvim'
rockspec_format = '3.0'
package = 'rocks.nvim'
version = modrev ..'-'.. specrev
description = {
  summary = 'Neovim plugin management inspired by Cargo, powered by luarocks',
  labels = { 'neovim' } ,
  homepage = 'https://github.com/nvim-neorocks/rocks.nvim',
  license = 'GPL-3.0'
}
dependencies = { 'lua >= 5.1', 'toml-edit >= 0.3.6', 'fidget.nvim >= 1.1.0', 'fzy', 'nvim-nio', 'rtp.nvim' }
test_dependencies = { }
source = {
  url = repo_url .. '/archive/' .. git_ref .. '.zip',
  dir = 'rocks.nvim-' .. '2.27.0',
}
if modrev == 'scm' or modrev == 'dev' then
  source = {
    url = repo_url:gsub('https', 'git')
  }
end
