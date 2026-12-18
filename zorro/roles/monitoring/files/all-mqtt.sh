#!/bin/sh
# ZED zedlet: forward selected ZFS events to MQTT (Home Assistant) via zfs-to-mqtt.
# Systems vault: Sysadm/HowTo - System Monitoring, Phase 4.
# Must be root-owned and not group/other-writable, or ZED ignores it.

[ -f "${ZED_ZEDLET_DIR}/zed.rc" ] && . "${ZED_ZEDLET_DIR}/zed.rc"
. "${ZED_ZEDLET_DIR}/zed-functions.sh"

case "${ZEVENT_SUBCLASS}" in
    scrub_finish|resilver_start|resilver_finish|io_failure|deadman|probe_failure)
        ;;
    statechange)
        # Same states ZED's own statechange-notify.sh reports; a return to ONLINE
        # shows up as the pool's Health entity changing instead.
        case "${ZEVENT_VDEV_STATE_STR}" in
            FAULTED|DEGRADED|REMOVED|UNAVAIL) ;;
            *) exit 0 ;;
        esac
        ;;
    checksum|io|data)
        # These can arrive in thousands. At most one per pool+device+type per
        # ZED_NOTIFY_INTERVAL_SECS (zed.rc: 3600). The error counters in HA keep
        # counting regardless.
        zed_rate_limit "${ZEVENT_POOL};${ZEVENT_VDEV_GUID};${ZEVENT_SUBCLASS};mqtt" || exit 3
        ;;
    *)
        exit 0
        ;;
esac

/usr/local/sbin/zfs-to-mqtt --event >/dev/null 2>&1 &
exit 0
