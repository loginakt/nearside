# Splits every stream start in the PC's streaming log into "PC working" and "everything else".
# Usage: awk -f connect-times.awk sunshine.log
function ms(s, a){ split(s, a, /[-: .]/); return ((a[3]*24+a[4])*60+a[5])*60000 + a[6]*1000 + a[7] }
{ t = ms(substr($0, 2, 23)) }
/NVHTTP (launch|[Rr]esume) trace #[0-9]+ entered/ { kind = ($0 ~ /launch trace/) ? "launch" : "resume"; t0 = t; host = -1; enc = 0; open = 1; next }
open && /worker-completed elapsed_ms=/ { host = $0; sub(/.*elapsed_ms=/, "", host); host += 0; next }
open && /CLIENT CONNECTED/ { conn = t - t0; wait = 1; next }
open && wait && /created encoder/ { if (host >= 0) printf "%s %d %d %d\n", kind, host, conn, t - t0; open = 0; wait = 0 }
