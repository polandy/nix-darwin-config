{ ... }: {
  imports = [
    ./base.nix
    ./claude-global.nix
    ./cli-tools.nix
    ./fish.nix
    ./git.nix
    ./mise.nix
    ./nvim.nix
    ./starship.nix
    ./tmux.nix
    ./vim.nix
    ./zoxide.nix
    ./zsh.nix
  ];
}
