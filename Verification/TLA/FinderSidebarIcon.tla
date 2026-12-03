---- MODULE FinderSidebarIcon ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Init == \E custom \in BOOLEAN :
    s = [platform |-> custom, installed |-> FALSE, active |-> FALSE, selection |-> "none",
         resolved |-> "none", identity |-> "android-devices", tint |-> "none", reopened |-> FALSE]
Package ==
    /\ ~s.installed /\ s' = [s EXCEPT !.installed = TRUE, !.selection = "BrassScoutSidebar"]
Activate ==
    /\ s.installed /\ ~s.active /\ s' = [s EXCEPT !.active = TRUE]
Show ==
    /\ s.active /\ s.resolved = "none"
    /\ s' = IF s.platform
             THEN [s EXCEPT !.resolved = s.selection, !.tint = "native"]
             ELSE [s EXCEPT !.resolved = "systemDefault", !.tint = "native"]
RestartFinder ==
    /\ s.active /\ ~s.reopened
    /\ s' = [s EXCEPT !.reopened = TRUE, !.resolved = "none", !.tint = "none"]
Next == Package \/ Activate \/ Show \/ RestartFinder
Spec == Init /\ [][Next]_s
CustomSidebarUsesProviderSymbolAndNativeTint ==
    s.resolved # "none" =>
        s.active /\ s.tint = "native" /\ s.resolved = IF s.platform THEN "BrassScoutSidebar" ELSE "systemDefault"
RenderingPreservesDomainIdentity == s.identity = "android-devices"
NoCustomSidebarAfterFinderRelaunch == ~(s.reopened /\ s.resolved = "BrassScoutSidebar")
NoSystemFallback == s.resolved # "systemDefault"
====
