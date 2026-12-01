# delivery_module's switch set (plan §3.1, G530): logos-delivery's own config.nims runs
# first as parent directory configuration, followed by these module-specific additions.
# Nothing here modifies upstream files outside logos_module/.

# Runtime filtering with TRACE compiled in so `log_level` configuration applies.
switch("define", "chronicles_runtime_filtering=on")
switch("define", "chronicles_log_level=TRACE")

# Logs go to stderr only, never stdout (which a Module Host may use for control).
switch("define", "chronicles_sinks=textlines[stderr]")
switch("define", "chronicles_colors=none")

# Delivery library feature defines (matching library/config.nims without nim-ffi).
switch("define", "discv5_protocol_id=d5waku")
switch("define", "libp2p_quic_support")
switch("define", "metrics")
switch("deepcopy", "on")

# Keep unused-import checks off under logos_module/ (as libp2p_module addition 3:
# Nim 2.2.14 flags three nim-libp2p 2.4.1 modules and --import:hostsignals).
switch("warning", "UnusedImport:off")
