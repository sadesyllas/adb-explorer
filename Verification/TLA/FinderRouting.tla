---- MODULE FinderRouting ----
EXTENDS Naturals

CONSTANT Control
VARIABLE s
Ports == {"A", "B"}
Proofs == {"uniqueIntended", "overlap", "replacement", "unverified", "empty"}
Snapshot(port, generation, devices) == [port |-> port, generation |-> generation, devices |-> devices]
NoSnapshot == Snapshot("none", 0, {})
AuthorizedDevices(evidence) ==
    CASE evidence = "uniqueIntended" -> {"intended"}
      [] evidence \in {"overlap", "replacement"} -> {"differentID"}
      [] OTHER -> {}

Init ==
    \E kind \in {"read", "write"} :
       s = [kind |-> kind, selected |-> "A", generation |-> 1, store |-> Snapshot("A", 1, {"intended"}),
            displayed |-> {"intended"}, captured |-> [p \in Ports |-> NoSnapshot], attempted |-> {}, rejectedOldAfterNew |-> FALSE,
            fetch |-> "idle", bound |-> NoSnapshot, used |-> "none", proofB |-> "none", attempt |-> 0]

Capture(port, proof) ==
    /\ s.selected = port /\ s.captured[port] = NoSnapshot
    /\ IF port = "A" THEN proof = "uniqueIntended" ELSE TRUE
    /\ s' = [s EXCEPT !.captured[port] = Snapshot(port, s.generation, IF port = "A" THEN {"intended", "formerOnly"} ELSE AuthorizedDevices(proof)),
                       !.proofB = IF port = "B" THEN proof ELSE @]

Switch ==
    /\ s.selected = "A"
    /\ s' = [s EXCEPT !.selected = "B", !.generation = 2, !.store = NoSnapshot]

AttemptCommit(port) ==
    /\ s.captured[port] # NoSnapshot /\ port \notin s.attempted
    /\ LET publication == s.captured[port]
           current == publication.port = s.selected /\ publication.generation = s.generation
           verified == (port # "B" \/ s.proofB # "unverified")
           injectLateWrite == Control = "acceptRetiredPublisher" /\ port = "A" /\ s.store.port = "B"
           mayWrite == verified /\ (current \/ injectLateWrite)
       IN s' = [s EXCEPT !.attempted = @ \cup {port},
                         !.store = IF mayWrite THEN publication ELSE @,
                         !.displayed = IF mayWrite THEN publication.devices ELSE @,
                         !.rejectedOldAfterNew = @ \/ (~mayWrite /\ ~current /\
                             port = "A" /\ s.store = Snapshot("B", 2, {"intended"}))]

BeginRequest ==
    /\ s.fetch = "idle" /\ s.store.port = "A" /\ "intended" \in s.store.devices
    /\ s' = [s EXCEPT !.fetch = "waiting", !.bound = s.store, !.attempt = 1]

Dispatch ==
    /\ s.fetch = "waiting"
    /\ s' = [s EXCEPT !.fetch = "dispatched", !.used = s.bound.port]

Fail ==
    /\ s.fetch \in {"waiting", "dispatched"}
    /\ s' = [s EXCEPT !.fetch = "failed"]

Retry ==
    /\ s.fetch = "failed" /\ s.attempt = 1 /\ s.selected = "B"
    /\ LET allowed == s.store.port = "B" /\ "intended" \in s.store.devices
       IN s' = [s EXCEPT !.fetch = IF allowed THEN "waiting" ELSE "refused",
                         !.bound = IF allowed THEN s.store ELSE NoSnapshot,
                         !.attempt = 2, !.used = "none"]

Next == Switch \/ (\E p \in Ports : AttemptCommit(p) \/ (\E proof \in Proofs : Capture(p, proof))) \/
        BeginRequest \/ Dispatch \/ Fail \/ Retry
Spec == Init /\ [][Next]_s

PublishedSnapshotMatchesSelection ==
    s.store # NoSnapshot => s.store.port = s.selected /\ s.store.generation = s.generation
PublishedSuccessorDevicesComeFromItsSnapshot ==
    s.store.port = "B" => s.store = s.captured["B"] /\ s.displayed = s.store.devices /\ "B" \in s.attempted
OutstandingRequestNeverReroutes ==
    s.used # "none" => s.used = s.bound.port /\ (s.attempt = 1 => s.used = "A")
NewEndpointRequiresIntendedIdentity ==
    s.used = "B" => s.attempt = 2 /\ "intended" \in s.bound.devices /\ s.proofB = "uniqueIntended"

NoRetiredPublicationIgnored == ~s.rejectedOldAfterNew
NoOldRequestAfterSwitch == ~(s.selected = "B" /\ s.used = "A")
NoIntendedDeviceRetry == s.used # "B"
NoAmbiguousRetryRefusal ==
    ~(s.proofB = "overlap" /\ s.store.port = "B" /\ s.fetch = "refused")
NoEmptySnapshotAfterSwitch ==
    ~(s.store = Snapshot("B", 2, {}) /\ s.proofB = "empty")
NoCachedViewWhileUnconfirmed ==
    ~(s.selected = "B" /\ s.store = NoSnapshot /\ s.displayed = {"intended"})
====
