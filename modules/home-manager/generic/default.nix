{ ... }: {
  imports = [
    ./base.nix
    ./claude-global.nix
    ./claude-read-denials.nix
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
