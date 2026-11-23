// Only linked into the injectable dylib (scripts/build-dylib.sh), never into the SPM library,
// so apps that integrate AgentBridge as a package keep full control over when it starts.
extern void agentbridge_autostart(void);

__attribute__((constructor))
static void agentbridge_constructor(void) {
    agentbridge_autostart();
}
