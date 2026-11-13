package hysteria

// Called after core.Retire, before publishing another physical network. Retired
// core contexts cannot repopulate this pool while it is being drained.
func CloseRuntimeDialers() {
	manager.Lock()
	clients := manager.m
	manager.m = make(map[dialerConf]*client)
	manager.Unlock()
	// Cancel every pending handshake first, before waiting for client locks.
	for _, client := range clients {
		client.cancelLifetime()
	}
	for _, client := range clients {
		client.clean(true)
	}
}
