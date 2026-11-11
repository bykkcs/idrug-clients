package dns

// Shared with host tests; the gomobile entry point remains Android-only.
func SetNetworkDNS(lookup func(string) string) {
    installDefaultResolver(newNetworkResolver(lookup))
}
