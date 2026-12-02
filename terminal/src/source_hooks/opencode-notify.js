async function server() {
  return { event: async ({ event }) => {
    if (event?.type === 'session.idle' || event?.type === 'session.updated') signal();
  } };
}
export const CliTokenUsage = server;
export default { id: 'clis-token-usage', server, setup: async () => {} };
