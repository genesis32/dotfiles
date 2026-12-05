#!/usr/bin/env bash
set -u

DOTFILES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "$(uname -s)" in
  Darwin) OS=darwin ;;
  Linux)  OS=linux ;;
  *)      echo "unsupported platform: $(uname -s)" >&2; exit 1 ;;
esac

# link <src-in-dotfiles> <dest>
#
# If the dest (or a parent of it) is already a symlink back into $DOTFILES,
# `ln -sfn` resolves through it and writes into the repo -- clobbering the
# source with a link to itself when the names match, or dropping a stray file
# in the working tree when they don't. Either way, bail out.
link() {
  local src="$DOTFILES/$1" dest="$2" destdir
  destdir="$(dirname "$dest")"
  mkdir -p "$destdir"

  local realdir="$(cd "$destdir" && pwd -P)"
  if [ "$realdir" = "$DOTFILES" ] || [ "${realdir#"$DOTFILES"/}" != "$realdir" ]; then
    echo "skipping $dest: resolves inside $DOTFILES (is a parent dir symlinked into the repo?)" >&2
    return
  fi

  ln -sfn "$src" "$dest"
}

# pick one package manager up front. on linux the native managers win over a
# linuxbrew that happens to be on PATH, so a package lands where the rest of
# the system can see it.
case "$OS" in
  darwin) PKG_MGRS="brew" ;;
  linux)  PKG_MGRS="apt-get dnf pacman brew" ;;
esac

PKG_MGR=""
for mgr in $PKG_MGRS; do
  if command -v "$mgr" >/dev/null 2>&1; then
    PKG_MGR="$mgr"
    break
  fi
done

APT_UPDATED=0

# install_pkg <name> [brew=<pkg>] [apt=<pkg>] [dnf=<pkg>] [pacman=<pkg>]
#
# Installs <name>, skipping the work when the package manager already has it.
# Package names differ per manager, so override the ones that don't match
# <name>; a brew name prefixed with "cask:" is installed as a cask. Returns
# non-zero rather than exiting, so each caller decides whether a failure is
# fatal.
install_pkg() {
  local name="$1" pkg="$1" key
  shift

  case "$PKG_MGR" in
    brew)    key=brew ;;
    apt-get) key=apt ;;
    dnf)     key=dnf ;;
    pacman)  key=pacman ;;
    *)       echo "no supported package manager; install $name manually" >&2; return 1 ;;
  esac

  while [ $# -gt 0 ]; do
    case "$1" in
      "$key"=*) pkg="${1#*=}" ;;
    esac
    shift
  done

  case "$PKG_MGR" in
    brew)
      if [ "$pkg" != "${pkg#cask:}" ]; then
        pkg="${pkg#cask:}"
        brew list --cask "$pkg" >/dev/null 2>&1 || brew install --cask "$pkg"
      else
        brew list --formula "$pkg" >/dev/null 2>&1 || brew install "$pkg"
      fi
      ;;
    apt-get)
      # dpkg -s still succeeds for a removed-but-not-purged package, so match
      # on the status field rather than the exit code.
      dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed" && return 0
      # apt-get update is the slow part; once per run is enough.
      [ "$APT_UPDATED" = 1 ] || { sudo apt-get update && APT_UPDATED=1; }
      sudo apt-get install -y "$pkg"
      ;;
    dnf)
      rpm -q "$pkg" >/dev/null 2>&1 || sudo dnf install -y "$pkg"
      ;;
    pacman)
      pacman -Q "$pkg" >/dev/null 2>&1 || sudo pacman -S --noconfirm "$pkg"
      ;;
  esac
}

link .tmux.conf "$HOME/.tmux.conf"
link .vimrc "$HOME/.vimrc"
link .ideavimrc "$HOME/.ideavimrc"
link .config/nvim/init.lua "$HOME/.config/nvim/init.lua"

# ghostty reads ~/.config/ghostty/config on both linux and macos. The shared
# config pulls in ./os.conf, which points at the per-platform overrides.
link .config/ghostty/config "$HOME/.config/ghostty/config"
link ".config/ghostty/os.$OS" "$HOME/.config/ghostty/os.conf"

# on macos ghostty ALSO reads Application Support, which wins over ~/.config;
# move any hand-written one aside so the dotfiles config is what takes effect.
GHOSTTY_MAC_CONFIG="$HOME/Library/Application Support/com.mitchellh.ghostty/config"
if [ "$OS" = darwin ] && [ -f "$GHOSTTY_MAC_CONFIG" ] && [ ! -L "$GHOSTTY_MAC_CONFIG" ]; then
  backup="$GHOSTTY_MAC_CONFIG.bak"
  [ -e "$backup" ] && backup="$backup.$(date +%Y%m%d%H%M%S)"
  mv "$GHOSTTY_MAC_CONFIG" "$backup"
  echo "moved $GHOSTTY_MAC_CONFIG -> $backup"
fi

# claude skills -- copied, not linked. each skill in the repo replaces the
# same-named one in ~/.claude/skills; skills that only exist there are left
# alone. refuse if that dir resolves into the repo, or the rm -rf below would
# delete the sources.
CLAUDE_SKILLS="$HOME/.claude/skills"
mkdir -p "$CLAUDE_SKILLS"
skills_real="$(cd "$CLAUDE_SKILLS" && pwd -P)"
if [ "$skills_real" = "$DOTFILES" ] || [ "${skills_real#"$DOTFILES"/}" != "$skills_real" ]; then
  echo "skipping claude skills: $CLAUDE_SKILLS resolves inside $DOTFILES" >&2
else
  for skill in "$DOTFILES"/.claude/skills/*/; do
    [ -d "$skill" ] || continue
    skill="${skill%/}"
    name="$(basename "$skill")"
    rm -rf "$CLAUDE_SKILLS/$name"
    cp -R "$skill" "$CLAUDE_SKILLS/$name"
  done
fi

# jetbrains mono -- the family the ghostty config asks for. a missing font only
# costs a fallback glyph, so warn instead of exiting.
install_pkg jetbrains-mono \
  brew=cask:font-jetbrains-mono \
  apt=fonts-jetbrains-mono \
  dnf=jetbrains-mono-fonts \
  pacman=ttf-jetbrains-mono ||
  echo "install JetBrains Mono manually for ghostty" >&2

# zsh -- everything below assumes it, so a failure here is fatal. the command -v
# guard is load-bearing: macos ships /bin/zsh, which brew doesn't know about, so
# gating on the package check alone would install a second zsh and point the
# chsh below at it. (if /bin/zsh is genuinely missing, brew zsh is the fallback,
# which is what the old "zsh not found on macos?" bail-out gave up on.)
if ! command -v zsh >/dev/null 2>&1; then
  install_pkg zsh || {
    echo "install zsh manually, then re-run this script" >&2
    exit 1
  }
fi

ZSH_PATH="$(command -v zsh)"

if [ ! -d "$HOME/.oh-my-zsh" ]; then
  RUNZSH=no CHSH=no sh -c \
    "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"
fi

rm -f "$HOME/.zshrc"
link .zshrc "$HOME/.zshrc"

ZSH_CUSTOM="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
for plugin in zsh-syntax-highlighting zsh-autosuggestions zsh-history-substring-search; do
  dest="$ZSH_CUSTOM/plugins/$plugin"
  if [ -d "$dest" ]; then
    git -C "$dest" pull --ff-only
  else
    git clone "https://github.com/zsh-users/$plugin" "$dest"
  fi
done

# make zsh the login shell
if [ "$SHELL" != "$ZSH_PATH" ]; then
  if ! grep -qxF "$ZSH_PATH" /etc/shells; then
    echo "$ZSH_PATH" | sudo tee -a /etc/shells >/dev/null
  fi
  chsh -s "$ZSH_PATH" || echo "chsh failed; run: chsh -s $ZSH_PATH" >&2
fi
