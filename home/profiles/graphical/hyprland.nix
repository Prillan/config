{ config, lib, pkgs, catppuccin-palette-src, ... }:
with builtins;
with lib;
let
  cfg = config.profiles.graphical.hyprland;

  palette = fromJSON (readFile "${catppuccin-palette-src}/palette.json");
  c = palette.${config.catppuccin.flavor}.colors;
  accent = c.${config.catppuccin.accent};

  # Palette .hex values carry a leading "#", hence the substring.
  raw  = entry: substring 1 6 entry.hex;            # "1e66f5"
  rgba = entry: alpha: "rgba(${raw entry}${alpha})"; # "rgba(1e66f5ff)"

  lockCommand = cfg.lockCommand;
  grimblast   = "${pkgs.grimblast}/bin/grimblast";

  hyprctlBin = "${config.wayland.windowManager.hyprland.package}/bin/hyprctl";

  # One list covers every location: a rule whose output isn't plugged in
  # simply doesn't apply.
  #
  # Desk layout: Asus (1080p) on the left, Samsung (1440p) to its right,
  # bottom edges aligned (the Asus is 360px shorter, hence y=360). The laptop
  # panel sits to the right of the Samsung, at the origin.
  #
  # The laptop position is fixed rather than auto-right: Hyprland places auto
  # outputs in connection order, and an eDP-1 re-enabled by hypr-lid joins the
  # end of that list, so auto-right would put it after whatever else is
  # plugged in. The laptop is at 0x0 because auto-center-* centres on a
  # bounding box that includes the origin.
  # Modes are spelled out rather than using highrr/highres: on this pair those
  # keywords resolve inconsistently (highrr picks the Samsung's 1024x768@75.03
  # over 2560x1440@74.998, since it optimises refresh alone).
  #
  # The Samsung is held at 60Hz, not its 75Hz max: UHD 620 cannot drive
  # 2560x1440@75 alongside the Asus at 1920x1080 at all — the second modeset
  # fails its atomic commit and the Asus silently drops to 1680x1050. At the
  # Samsung's 59.951 the Asus gets its full 1920x1080@143.61. Use hypr-solo if
  # you want a single monitor at its own maximum.
  # Specific rules win over the wildcard, so the fallback goes last.
  monitors = [
    { output = "desc:ASUSTek COMPUTER INC VG259 L6LMQS191984";
      mode = "1920x1080@143.61"; position = "-4480x360"; scale = "1"; }
    { output = "desc:Samsung Electric Company LS27A600U H4ZRC01423";
      mode = "2560x1440@59.951"; position = "-2560x0"; scale = "1"; }
    { output = "eDP-1";
      mode = "preferred"; position = "0x0"; scale = cfg.laptopScale; }
    { output = "";
      mode = "preferred"; position = cfg.fallbackPosition; scale = "1"; }
  ];

  # Lua string literal; JSON string escapes are valid Lua.
  q = builtins.toJSON;
  # `hyprctl eval` runs Lua inside the running compositor.
  hyprEval = code: "${hyprctlBin} eval ${lib.escapeShellArg code}";
  dpms = action: "${hyprctlBin} dispatch ${lib.escapeShellArg "hl.dsp.dpms({ action = \"${action}\" })"}";

  # `hypr-solo <name-or-description-substring>` blanks every other output;
  # `hypr-solo all` (or any `hyprctl reload`) restores the configured layout.
  hyprSolo = pkgs.writeShellApplication {
    name = "hypr-solo";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      target="''${1:-all}"

      # Always start from the configured layout, so an output that a previous
      # run switched off is back before we decide what to disable.
      ${hyprctlBin} reload >/dev/null
      if [ "$target" = all ]; then
        exit 0
      fi
      sleep 1

      monitors=$(${hyprctlBin} monitors all -j)
      keep=$(jq -r --arg t "$target" '
        [ .[] | select(((.name + " " + .description) | ascii_downcase)
                       | contains($t | ascii_downcase)) ]
        | .[0].name // empty' <<< "$monitors")

      if [ -z "$keep" ]; then
        echo "hypr-solo: no monitor matching '$target'" >&2
        jq -r '.[] | "  \(.name): \(.description)"' <<< "$monitors" >&2
        exit 1
      fi

      for name in $(jq -r '.[].name' <<< "$monitors"); do
        if [ "$name" != "$keep" ]; then
          ${hyprctlBin} eval "hl.monitor({ output = \"$name\", disabled = true })" >/dev/null
        fi
      done
    '';
  };

  # Wofi front-end for the above, bound to $mod SHIFT, M.
  hyprSoloPick = pkgs.writeShellApplication {
    name = "hypr-solo-pick";
    runtimeInputs = [ pkgs.jq pkgs.wofi hyprSolo ];
    text = ''
      choice=$( { echo "All monitors";
                  ${hyprctlBin} monitors all -j \
                    | jq -r '.[] | "\(.name): \(.description)"'; } \
                | wofi --dmenu --prompt "Use only" ) || exit 0

      case "$choice" in
        "")             exit 0 ;;
        "All monitors") hypr-solo all ;;
        *)              hypr-solo "''${choice%%:*}" ;;
      esac
    '';
  };

  # Clamshell handling.
  #
  #  * Level-triggered, never edge-triggered. Opening the lid is what wakes the
  #    machine, so the `switch:off` event fires while Hyprland is still frozen
  #    and is simply lost. Read the real lid position instead, and run this from
  #    after_sleep_cmd too so resume always re-converges.
  #  * Only ever disable eDP-1 while some other output is live. Blanking the
  #    sole output leaves Hyprland with zero monitors: it survives (the last
  #    disconnect drops it into an "unsafe state" behind a headless fallback
  #    output) but a headless output is not a screen, so nothing renders, no
  #    modeset happens, and there is no VT to escape to -- the machine looks
  #    dead and only the power button gets you out.
  #
  # That second test is really "am I docked?", which is the only case worth
  # acting on: logind already suspends on an undocked lid close
  # (HandleLidSwitch) and ignores a docked one (HandleLidSwitchDocked=ignore),
  # so there is nothing for us to do when no external output is attached.
  # Hyprland itself has no lid/clamshell setting -- switch binds are the only
  # hook.
  hyprLid = pkgs.writeShellApplication {
    name = "hypr-lid";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      # "state:      open" / "state:      closed"
      lidstate=$(cat /proc/acpi/button/lid/*/state 2>/dev/null | head -1)
      others=$(${hyprctlBin} monitors -j | jq '[ .[] | select(.name != "eDP-1") ] | length')

      if [ "''${others:-0}" -gt 0 ]; then
        case "$lidstate" in
          *closed*) ${hyprEval ''hl.monitor({ output = "eDP-1", disabled = true })''} ; exit 0 ;;
        esac
      fi

      ${hyprEval ''hl.monitor({ output = "eDP-1", disabled = false })''}
    '';
  };

  # Toggles the active workspace between dwindle and monocle. The rule lives
  # in memory only, so a config reload puts every workspace back to dwindle.
  hyprLayout = pkgs.writeShellApplication {
    name = "hypr-layout";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      ws=$(${hyprctlBin} activeworkspace -j)
      id=$(jq -r .id <<<"$ws")
      [ "$id" -gt 0 ] || id="name:$(jq -r .name <<<"$ws")"
      case "$(jq -r .tiledLayout <<<"$ws")" in
        monocle) next=dwindle ;;
        *)       next=monocle ;;
      esac
      ${hyprctlBin} eval "hl.workspace_rule({ workspace = \"$id\", layout = \"$next\" })"
    '';
  };

in
{
  options.profiles.graphical.hyprland = {
    enable = mkEnableOption "Hyprland graphical profile";
    fallbackPosition = mkOption {
      type = types.str;
      default = "auto";
      example = "auto-center-up";
      description = "Position for outputs without a specific rule.";
    };
    laptopScale = mkOption {
      type = types.str;
      default = "1";
      example = "1.566667";
      description = "Scale for eDP-1. Must divide the panel into whole logical pixels.";
    };
    lockCommand = mkOption {
      type = types.str;
      default = "${pkgs.hyprlock}/bin/hyprlock";
      example = "/usr/bin/hyprlock";
      description = "Screen locker binary. Use the distro's on non-NixOS, where nix's PAM can't read the system PAM config.";
    };
  };

  config = mkIf cfg.enable {
    profiles.graphical.common.enable = true;

    catppuccin.enable = true;
    catppuccin.flavor = mkDefault "latte";
    catppuccin.accent = mkDefault "blue";
    catppuccin.cache.enable = true;

    home.packages = [
      pkgs.grimblast
      pkgs.wofi
      pkgs.bluetui # opened by waybar's bluetooth module
      pkgs.wl-clipboard
      pkgs.brightnessctl
      hyprSolo
      hyprLid
      hyprSoloPick
      hyprLayout
    ];

    catppuccin.cursors.enable  = true;
    home.pointerCursor = {
      enable = true;
      size = 24;
      gtk.enable = true;
      x11.enable = true;
    };
    gtk.cursorTheme.size = config.home.pointerCursor.size;
    catppuccin.gtk.icon.enable = true; # Papirus icons with catppuccin folder colours

    # Style GTK3 classic menus (Emacs menu bar, mostly) with the Catppuccin
    # palette. Scoped to menubar/menu/menuitem so it doesn't touch modern
    # GTK apps that use headerbars instead.
    home.file.".config/gtk-3.0/gtk.css".text = ''
      menubar, menu, menuitem {
        font-family: "DejaVu Sans", sans-serif;
        font-size: 10pt;
      }

      menubar {
        background-color: ${c.base.hex};
        color: ${c.text.hex};
        border-bottom: 1px solid ${c.surface0.hex};
      }

      menubar > menuitem {
        background-color: ${c.base.hex};
        color: ${c.text.hex};
        padding: 4px 8px;
      }

      menubar > menuitem:hover,
      menubar > menuitem:active {
        background-color: ${c.surface0.hex};
        color: ${c.text.hex};
      }

      menu {
        background-color: ${c.mantle.hex};
        color: ${c.text.hex};
        border: 1px solid ${c.surface0.hex};
        padding: 4px 0;
      }

      menu > menuitem {
        color: ${c.text.hex};
        padding: 4px 12px;
      }

      menu > menuitem:hover,
      menu > menuitem:active {
        background-color: ${accent.hex};
        color: ${c.base.hex};
      }

      menu > separator {
        background-color: ${c.surface1.hex};
        min-height: 1px;
        margin: 4px 0;
      }
    '';

    programs.emacs.package = pkgs.emacs-git-pgtk;
    dev.dotEmacs.extraLines = ''
      (setq catppuccin-flavor '${config.catppuccin.flavor})
      (load-theme 'catppuccin t)

      ;; catppuccin's default magit-diff faces put green/red text on a
      ;; surface1 background — low contrast, especially on latte. Tint the
      ;; background instead and let the foreground fall back to normal text.
      (with-eval-after-load 'magit
        (let* ((green (catppuccin-color 'green))
               (red   (catppuccin-color 'red))
               (text  (catppuccin-color 'text)))
          (custom-set-faces
           `(magit-diff-added             ((t (:background ,(catppuccin-recolor green 75) :foreground ,text :extend t))))
           `(magit-diff-added-highlight   ((t (:background ,(catppuccin-recolor green 60) :foreground ,text :extend t))))
           `(magit-diff-removed           ((t (:background ,(catppuccin-recolor red   75) :foreground ,text :extend t))))
           `(magit-diff-removed-highlight ((t (:background ,(catppuccin-recolor red   60) :foreground ,text :extend t)))))))
    '';

    services.mako.enable = true;
    catppuccin.mako.enable = true;

    programs.kitty = {
      enable = true;
      settings = {
        enable_audio_bell       = false;
        touch_scroll_multiplier = 5;
        # Hyprland reports tiled windows as maximized (xdg_toplevel state
        # MAXIMIZED), so kitty persists "window-state": "maximized" to
        # ~/.cache/kitty/main.json on every exit.
        remember_window_size    = false;
      };
    };

    catppuccin.kitty.enable = true;

    wayland.windowManager.hyprland = {
      enable = true;
      systemd.enable = true;
      xwayland.enable = true;
      configType = "lua";

      # Each attribute renders as `hl.<name>(...)`; lists give one call each.
      settings = {
        monitor = monitors;

        env = map (kv: { _args = kv; }) [
          [ "XCURSOR_SIZE" (toString config.home.pointerCursor.size) ]
          [ "XCURSOR_THEME" config.home.pointerCursor.name ]
          [ "SDL_VIDEODRIVER" "wayland" ]
          [ "QT_QPA_PLATFORM" "wayland" ]
          [ "QT_WAYLAND_DISABLE_WINDOWDECORATION" "1" ]
          [ "_JAVA_AWT_WM_NONREPARENTING" "1" ]
        ];

        config = {
          general = {
            gaps_in       = 5;
            gaps_out      = 10;
            border_size   = 2;
            col = {
              active_border   = { colors = [ (rgba accent "ff") (rgba c.lavender "ff") ]; angle = 45; };
              inactive_border = rgba c.surface1 "ff";
            };
            layout        = "dwindle";
            allow_tearing = false;
          };

          decoration = {
            rounding         = 0;
            active_opacity   = 1.0;
            inactive_opacity = 0.95;
            blur = {
              enabled  = true;
              size     = 5;
              passes   = 2;
              vibrancy = 0.17;
            };
            shadow = {
              enabled      = true;
              range        = 8;
              render_power = 3;
              color        = "rgba(00000033)";
            };
          };

          animations.enabled = true;

          input = {
            kb_layout    = "se";
            follow_mouse = 1;
            sensitivity  = 0;
            touchpad = {
              natural_scroll = false;
              tap_to_click   = true;
              drag_lock      = 1;
            };
          };

          gestures.workspace_swipe_touch = true;

          dwindle.preserve_split = true;

          misc = {
            force_default_wallpaper = 0;
            disable_hyprland_logo   = true;
            background_color        = "rgb(${raw c.base})";
          };
        };

        curve = {
          _args = [ "easeOut" { type = "bezier"; points = [ [ 0.16 1 ] [ 0.3 1 ] ]; } ];
        };

        animation = [
          { leaf = "windows";    enabled = true; speed = 5;  bezier = "easeOut"; style = "slide"; }
          { leaf = "windowsOut"; enabled = true; speed = 5;  bezier = "easeOut"; style = "slide"; }
          { leaf = "border";     enabled = true; speed = 10; bezier = "default"; }
          { leaf = "fade";       enabled = true; speed = 5;  bezier = "default"; }
          { leaf = "workspaces"; enabled = true; speed = 5;  bezier = "easeOut"; style = "slide"; }
        ];
      };

      extraConfig = ''
        local mod = "SUPER"
        local function key(k) return mod .. " + " .. k end
        local exec = hl.dsp.exec_cmd

        hl.bind(key("Return"), exec("kitty"))
        hl.bind(key("P"), exec(${q "${pkgs.wofi}/bin/wofi --show drun"}))
        hl.bind(key("SHIFT + Q"), hl.dsp.window.close())
        hl.bind(key("SHIFT + E"), hl.dsp.exit())
        hl.bind(key("F"), hl.dsp.window.fullscreen())
        hl.bind(key("Space"), hl.dsp.window.float({ action = "toggle" }))

        for _, d in ipairs({ "left", "right", "up", "down" }) do
          hl.bind(key(d), hl.dsp.focus({ direction = d }))
          hl.bind(key("SHIFT + " .. d), hl.dsp.window.move({ direction = d }))
        end

        -- § moves the current workspace to the next monitor.
        hl.bind(key("code:49"), hl.dsp.workspace.move({ monitor = "+1" }))
        hl.bind(key("SHIFT + M"), exec(${q "${hyprSoloPick}/bin/hypr-solo-pick"}))

        -- Layout toggle and window cycling. `tiled` hands cycling to monocle;
        -- its backwards hand-off is broken (it reads as forward), so
        -- Shift+Tab asks monocle directly and dwindle ignores that message.
        hl.bind(key("W"), exec(${q "${hyprLayout}/bin/hypr-layout"}))
        hl.bind(key("Tab"), hl.dsp.window.cycle_next({ tiled = true }))
        hl.bind(key("SHIFT + Tab"), hl.dsp.layout("cycleprev"))
        hl.bind(key("SHIFT + Tab"), hl.dsp.window.cycle_next({ next = false }))
        hl.bind(key("SHIFT + Escape"), exec(${q lockCommand}))

        -- Screenshots: clipboard + file
        hl.bind("Print", exec(${q "${grimblast} --notify --freeze copysave area"}))
        hl.bind(key("Print"), exec(${q "${grimblast} --notify copysave active"}))
        hl.bind(key("SHIFT + Print"), exec(${q "${grimblast} --notify --freeze copysave area"}))
        hl.bind(key("ALT + Print"), exec(${q "${grimblast} --notify copysave output"}))

        for i = 1, 10 do
          local k = tostring(i % 10) -- 10 is the 0 key
          hl.bind(key(k), hl.dsp.focus({ workspace = i }))
          hl.bind(key("SHIFT + " .. k), hl.dsp.window.move({ workspace = i }))
        end

        hl.bind(key("CTRL + left"),  hl.dsp.window.resize({ x = -20, y = 0, relative = true }), { repeating = true })
        hl.bind(key("CTRL + right"), hl.dsp.window.resize({ x = 20, y = 0, relative = true }),  { repeating = true })
        hl.bind(key("CTRL + up"),    hl.dsp.window.resize({ x = 0, y = -20, relative = true }), { repeating = true })
        hl.bind(key("CTRL + down"),  hl.dsp.window.resize({ x = 0, y = 20, relative = true }),  { repeating = true })

        hl.window_rule({
          name   = "float-bluetui",
          match  = { class = "^bluetui$" },
          float  = true,
          size   = "900 600",
          center = true,
        })

        hl.bind(key("mouse:272"), hl.dsp.window.drag(),   { mouse = true })
        hl.bind(key("mouse:273"), hl.dsp.window.resize(), { mouse = true })

        local brightnessctl = ${q "${pkgs.brightnessctl}/bin/brightnessctl"}
        local lid = ${q "${hyprLid}/bin/hypr-lid"}
        for k, cmd in pairs({
          XF86MonBrightnessDown = brightnessctl .. " set 5%-",
          XF86MonBrightnessUp   = brightnessctl .. " set 5%+",
          XF86AudioRaiseVolume  = "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+",
          XF86AudioLowerVolume  = "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-",
          XF86AudioMute         = "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle",
          XF86AudioMicMute      = "wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle",
          ["switch:on:Lid Switch"]  = lid,
          ["switch:off:Lid Switch"] = lid,
        }) do
          hl.bind(k, exec(cmd), { locked = true })
        end

        -- Runs on every load, including reloads (e.g. home-manager switch),
        -- which re-apply the eDP-1 rule and would light up a closed lid.
        hl.on("config.reloaded", function() hl.exec_cmd(lid) end)
      '';
    };

    # catppuccin/nix handles the full hyprlock theme (colors + default layout).
    programs.hyprlock.enable    = true;
    catppuccin.hyprlock.enable  = true;

    services.hypridle = {
      enable = true;
      settings = {
        general = {
          lock_cmd = "pidof hyprlock || ${lockCommand}";
          # Guarded like lock_cmd: unguarded, a lid-close right after an idle
          # lock spawns a second hyprlock that is refused the session lock
          # ("Seems we got yeeten. Is another lockscreen running?") and dies.
          before_sleep_cmd = "pidof hyprlock || ${lockCommand}";
          # hypr-lid here is the safety net for the lost lid-open edge: resume
          # re-derives eDP-1's state from the actual lid position, so the
          # session can never come back with no outputs at all.
          after_sleep_cmd = "${dpms "on"}; ${hyprLid}/bin/hypr-lid";
        };
        listener = [
          {
            timeout    = 300;
            on-timeout = "pidof hyprlock || ${lockCommand}";
          }
          {
            timeout    = 600;
            on-timeout = dpms "off";
            on-resume  = dpms "on";
          }
        ];
      };
    };

    # hypridle runs KillMode=control-group and spawns hyprlock as its own
    # child, so every restart of hypridle — any `home-manager switch`, for one
    # — kills a lock screen that happens to be up. Hyprland then sees its
    # ext-session-lock client die and, per protocol, keeps the session locked
    # forever behind the "lockscreen crashed, switch to a TTY" screen, with
    # nothing left that can authenticate. Kill only hypridle itself.
    systemd.user.services.hypridle.Service.KillMode = "process";

    catppuccin.waybar.enable = true;

    # Chevron modules (custom/arrow1..10, battery#leftarrow,
    # battery#arrow) are still defined in hyprland-config but removed
    # from modules-left/right. To restore the powerline look,
    # re-insert them between adjacent modules.
    programs.waybar = {
      enable = true;
      style = readFile ../../../waybar/hyprland-style-base.css;
      settings = {
        mainBar = fromJSON (readFile ../../../waybar/hyprland-config);
      };
      systemd.enable = true;
    };
  };
}
