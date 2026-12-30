#!/bin/bash
# Keeps a small test Mac from being swamped by its own simulator, which otherwise makes every measurement meaningless.
#
#   calm.sh start <device>   Starts a simulator and stops the services in it that have nothing to do with streaming.
#   calm.sh wait             Waits, up to ten minutes, until this Mac answers promptly again.
set -u

busiest() { echo "$(ps -A | wc -l | tr -d ' ') processes, load $(sysctl -n vm.loadavg), busiest:"; ps -Aro %cpu,rss,comm | head -8 | sed -E 's#/.*/##'; }

if [ "$1" = start ]; then
  sudo mdutil -a -i off > /dev/null 2>&1  # Spotlight on the Mac itself.
  xcrun simctl boot "$2"
  for _ in $(seq 60); do xcrun simctl spawn "$2" launchctl list > /dev/null 2>&1 && break; sleep 1; done
  # Push messages, widgets, Siri, photos, health, news, the App Store and iCloud.
  # Without an account, push alone retries for ever and fills the log so fast that it keeps a processor busy.
  for service in apsd chronod siriactionsd amsengagementd suggestd assistantd intelligenceflowd textunderstandingd \
      spotlightknowledged spotlightknowledged.updater mediaanalysisd photoanalysisd icloudmailagent activityawardsd \
      activitysharingd healthd healthappd newsd appstored cloudd remotemanagementd storagekitd proactived \
      triald geod weatherd searchd duetexpertd knowledgeconstructiond translationd parsecd; do
    xcrun simctl spawn "$2" launchctl bootout "system/com.apple.$service" > /dev/null 2>&1 && echo "stopped $service"
  done
  xcrun simctl bootstatus "$2" -b > /dev/null
  busiest
else
  busiest
  quick=0
  for second in $(seq 0 5 600); do
    before=$(perl -MTime::HiRes=time -e 'print time')
    taskpolicy -b /usr/bin/true  # Runs at the lowest priority, so it is slow while anything else is waiting.
    took=$(perl -MTime::HiRes=time -e 'printf "%.0f", (time - $ARGV[0]) * 1000' "$before")
    if [ "$took" -lt 300 ]; then quick=$((quick + 1)); else quick=0; fi
    [ "$((second % 60))" = 0 ] && echo "after $second s: $took ms"
    [ "$quick" -ge 6 ] && break
    sleep 5
  done
  echo "waited $second s, and the last try took $took ms"
  busiest
fi
exit 0
