export default {
  id: 'clis-token-usage',
  register(api) {
    api.on('agent_end', signal);
  },
};
