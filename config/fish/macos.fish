eval "$(/opt/homebrew/bin/brew shellenv)"

set -x SHELL /opt/homebrew/bin/fish
set -x GOBIN $GOPATH/bin

fish_add_path --path /Library/TeX/texbin
# --move so ~/.local/bin stays ahead of /opt/homebrew/bin in nested shells
# (tmux, herdr): `brew shellenv` above passes --move, which pulls Homebrew to
# the front whenever ~/.local/bin is already in $PATH.
fish_add_path --path --prepend --move $HOME/.local/bin
