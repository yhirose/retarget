#!/bin/bash
# sheet.sh OUT FILES...: the stills side by side
o=$1; shift; i=(); for f in "$@"; do i+=(-i "$f"); done; n=$#
l=""; for ((k=0;k<n;k++)); do l+="[$k]scale=960:-1[a$k];"; done
for ((k=0;k<n;k++)); do l+="[a$k]"; done
y=""; for ((k=0;k<n;k++)); do y+="$((k%2*960))_$((k/2*540))|"; done
ffmpeg -y -loglevel error "${i[@]}" -filter_complex "${l}xstack=inputs=$n:layout=${y%|}" -frames:v 1 "$o"
