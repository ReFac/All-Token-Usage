export default function usage(pi) {
  pi.on('turn_end', signal);
  pi.on('session_shutdown', signal);
}
