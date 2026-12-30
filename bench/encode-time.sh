#!/usr/bin/env bash
# Times the PC's video encoder one frame at a time, with the settings the streaming host uses (HEVC, P1, ultra low latency).
# Usage: encode-time.sh path/to/ffmpeg
FF="$1"; N=1860
for m in 1434x660:60:10M 1920x1080:60:30M 2868x1320:120:60M; do IFS=: read -r s r b <<< "$m"
  src="testsrc2=s=$s:r=$r,format=nv12,loop=loop=30:size=60:start=0,trim=end_frame=$N,hwupload_cuda"
  for run in 1 2 3; do
    for what in upload encode; do
      if [ $what = upload ]; then out=(-f null -); else out=(-c:v hevc_nvenc -preset p1 -tune ull -zerolatency 1 -delay 0 -surfaces 1 -bf 0 -rc cbr -b:v $b -g 9999 -f null -); fi
      t=$("$FF" -hide_banner -nostdin -benchmark -init_hw_device cuda=c -filter_hw_device c -f lavfi -i "$src" "${out[@]}" 2>&1 | tee last-ffmpeg.log | grep -oE 'rtime=[0-9.]+' | cut -d= -f2)
      f=$(grep -oE 'frame= *[0-9]+' last-ffmpeg.log | tail -1 | grep -oE '[0-9]+')
      awk -v s=$s -v r=$r -v w=$what -v t="$t" -v f="$f" -v n=$run 'BEGIN{if(f>0 && t>0) printf "%s@%s run %d %-6s %d frames %.2f ms/frame\n", s, r, n, w, f, t*1000/f; else print s, w, "failed"}'
    done
  done
done
