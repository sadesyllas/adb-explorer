---- MODULE TransportIdentity ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
World == {"intended", "replacement", "ambiguous", "absent", "unauthorized"}
Kinds == {"usb", "session"}
Init == \E kind \in Kinds :
    s = [kind |-> kind, actual |-> "intended", serverSession |-> 0, authorized |-> FALSE,
         markerLive |-> kind = "session", checks |-> 0, proof |-> "none", result |-> "none",
         selectedActual |-> "none"]
ChangeTransport(actual) ==
    /\ s.actual = "intended"
    /\ s' = [s EXCEPT !.actual = actual, !.markerLive = FALSE]
RetireSession ==
    /\ s.serverSession = 0
    /\ s' = [s EXCEPT !.serverSession = 1, !.markerLive = FALSE]
ResolveFolder ==
    /\ s.checks = 0
    /\ s' = [s EXCEPT !.checks = 1,
                       !.authorized = s.actual = "intended" \/ (s.kind = "session" /\ s.actual = "replacement")]
SelectSocket ==
    /\ s.checks = 1
    /\ LET proved == s.authorized /\
                      IF s.kind = "usb" THEN s.actual = "intended"
                      ELSE s.markerLive /\ s.serverSession = 0 /\ s.actual = "intended"
       IN s' = [s EXCEPT !.checks = 2, !.selectedActual = s.actual,
                         !.proof = IF proved THEN s.kind ELSE "none",
                         !.result = IF proved THEN "allow" ELSE "refuse"]
Next == (\E a \in World \ {"intended"} : ChangeTransport(a)) \/ RetireSession \/ ResolveFolder \/ SelectSocket
Spec == Init /\ [][Next]_s
IORequiresIdentityEvidence == s.result = "allow" => s.selectedActual = "intended" /\ s.proof \in Kinds
NoMarkedSuccess == s.proof # "session"
NoUSBAuthorizedSuccess == s.proof # "usb"
NoRecycledTransportRejection ==
    ~(s.kind = "session" /\ s.authorized /\ s.selectedActual = "replacement" /\ s.result = "refuse")
====
