#!/bin/bash
# 시험용 MKV 만들기. 화면 밝기 = 20 + (프레임번호×7 mod 200), 소리 = 매초 뒤쪽 절반만 1kHz
set -e
SELF="$(cd "$(dirname "$0")" && pwd)/make.sh"
cd "$1"
V="color=c=black:s=640x360:r=24:d=20,format=yuv420p,geq=lum='20+mod(N*7,200)':cb=128:cr=128"
A="aevalsrc='0.5*sin(2*PI*1000*t)*gt(mod(t,1),0.5)':s=48000:d=20:c=stereo,aformat=channel_layouts=stereo"
F="ffmpeg -hide_banner -loglevel error -y -f lavfi -i $V -f lavfi -i"
ff() { ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$V" -f lavfi -i "$A" "$@"; }
X="-c:v libx264 -preset medium -crf 16 -bf 3 -g 72 -pix_fmt yuv420p"
# 화면 한 장마다 밝기가 달라 압축이 어려우니 crf를 낮게
ff $X -c:a aac h264_aac.mkv
ff $X -c:a libmp3lame h264_mp3.mkv
ff $X -c:a flac h264_flac.mkv
ff $X -c:a pcm_s24le h264_pcm24.mkv
ff $X -c:a libopus h264_opus.mkv
ff $X -c:a alac h264_alac.mkv
ff -c:v libx265 -x265-params "log-level=error:bframes=4:keyint=72:open-gop=1" -crf 14 -pix_fmt yuv420p -c:a ac3 hevc_ac3.mkv
ff -c:v libx265 -x265-params "log-level=error:keyint=72" -crf 14 -pix_fmt yuv420p10le -c:a eac3 hevc10_eac3.mkv
ff $X -c:a pcm_s32le -ar 192000 -f matroska -live 1 pipe:1 | cat > nocues.mkv
ff $X -c:a aac -f matroska -cluster_time_limit 500 smallcluster.mkv
ff -c:v libx264 -crf 16 -pix_fmt yuv420p10le -c:a dca -strict -2 bad_hi10_dts.mkv
ff -c:v libvpx-vp9 -b:v 2M -g 72 -c:a libopus vp9.webm
# 5.1: 채널 하나에만 소리 → 섞은 결과가 맞는지
for c in aac ac3 eac3 flac libopus; do
  i=0
  for ch in FL FR FC LFE BL BR; do
    for k in 0 1 2 3 4 5; do if [ $k = $i ]; then e[$k]="0.4*sin(2*PI*60*t)"; else e[$k]="0"; fi; done
    ffmpeg -hide_banner -loglevel error -y -f lavfi -i "aevalsrc='${e[0]}|${e[1]}|${e[2]}|${e[3]}|${e[4]}|${e[5]}':s=48000:d=3:c=5.1" -c:a $c -b:a 448k ch_${c}_$ch.mkv
    i=$((i+1))
  done
done
# 이상한 파일들: 확장자만 mkv인 mp4·ts, 앞에 쓰레기가 붙은 것, 트랙 정보가 맨 뒤에 있는 것
ff $X -c:a aac -f mp4 odd_mp4.mkv
ff $X -c:a aac -f mpegts odd_ts.mkv
(head -c 5000 /dev/zero; cat h264_aac.mkv) > odd_junk.mkv
ff $X -c:a aac -f mpegts ts_h264_aac.ts
ff $X -c:a ac3 -f mpegts -muxrate 24M ts_big_ac3.ts
ff -c:v libx265 -x265-params "log-level=error:bframes=4:keyint=72" -crf 14 -pix_fmt yuv420p10le -c:a eac3 -f mpegts -mpegts_m2ts_mode 1 m2ts_hevc10.m2ts
ff $X -c:a mp2 -f mpegts ts_mp2.ts
ff $X -flags +ilme+ildct -x264-params tff=1 -c:a aac -f mpegts ts_interlaced.ts
ff $X -c:a aac -ar 44100 -f flv flv_h264.flv
ff $X -c:a aac -ar 44100 -f flv -flvflags add_keyframe_index flv_index.flv
ff -c:v mpeg4 -vtag XVID -c:a libmp3lame old.avi
(head -c 777 /dev/urandom; tail -c +100000 ts_h264_aac.ts) > /dev/null
# 소리만 저장한 방송 녹화본: 조각마다 시각이 적힌 ID3 꼬리표가 붙은 AAC (확장자만 mkv), 꼬리표 없는 것, MP3
L="aevalsrc='0.5*sin(2*PI*1000*t)*gt(mod(t,1),0.5)':s=48000:d=240:c=stereo,aformat=channel_layouts=stereo"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$L" -c:a aac -b:a 128k -f adts long.aac
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$L" -c:a libmp3lame -b:a 128k -f mp3 raw_mp3.mkv
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "$L" -c:a ac3 -b:a 192k -f ac3 raw_ac3.mkv
cp long.aac raw_plain.mkv
python3 "$(dirname "$SELF")/hls.py" long.aac raw_hls.mkv raw_hls_gap.mkv raw_hls_broken.mkv
python3 "$(dirname "$SELF")/odd.py" h264_aac.mkv odd_latetracks.mkv odd_zlib.mkv
ls | wc -l
