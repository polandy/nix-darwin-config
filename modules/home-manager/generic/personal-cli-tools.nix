{ pkgs, ... }:

{
  home.packages = with pkgs; [
    aria2
    mistral-vibe
    opencode
    rclone
    tea
    yt-dlp
  ];
}
