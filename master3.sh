#!/bin/bash

movie="$1"
starttime="${2:-0}"
IPC=/tmp/charlietv3-ipc

if [[ "${CHARLIETV_LAYOUT:-qwerty}" == "dvorak" ]]; then
  INPUT_CONF="input3_dvorak.conf"
else
  INPUT_CONF="input3.conf"
fi

# With no movie, mpv opens idle on a black window; channel_osd3.lua shows the
# CharlieTV boot screen until charlietv4.sh loads the first channel.
file_args=()
[[ -n "$movie" ]] && file_args=("$movie" --start="$starttime")

#--no-input-default-bindings \
./mpv.AppImage "${file_args[@]}" \
    --really-quiet \
    --no-terminal \
    --pause \
    --msg-level=all=no \
    --display-tags-clr \
    --vo=gpu-next \
    --video-sync=display-resample \
    --input-conf="$INPUT_CONF" \
    --config-dir="." \
    --profile=norm \
    --input-ipc-server="$IPC" \
    --alang=en \
    --slang=it,en \
    --osd-playing-msg="" \
    --osd-playing-msg-duration=5000 \
    --osd-font="Nimbus Sans" \
    --osd-font-size=24 \
    --osd-color='#eb9605' \
    --osd-border-size=1 \
    --osd-shadow-offset=3 \
    --osd-shadow-color='#000000' \
    --sub-delay=0 \
    --speed=1 \
    --sub-scale=1 \
    --sub-align-x=center \
    --sub-pos=99 \
    --sub-margin-y=0 \
    --sub-border-color='#000000' \
    --sub-color='#eb9605' \
    --sub-font="Nimbus Sans" \
    --sub-border-size=1 \
    --sub-shadow-offset=3 \
    --sub-shadow-color='#000000' \
    --sub-ass-override=force \
    --embeddedfonts=no \
    --osd-fonts-dir=fonts \
    --sub-fonts-dir=fonts \
    --idle=yes \
    --force-window=yes \
    --script-opts-append=osc-idlescreen=no \
    --script=nextfile.lua \
    --script=channel_osd3.lua \
    --script=auto-nextfile.lua \
    --script=eofnotify3.lua \
    --script=charlietv3_keys.lua \
    --script=double_press.lua \
    --fullscreen
