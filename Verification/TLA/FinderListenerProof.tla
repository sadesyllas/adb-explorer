---- MODULE FinderListenerProof ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
World == {"same", "replacement", "forward", "ambiguous"}
Init == \E direct \in BOOLEAN, signed \in BOOLEAN :
    s = [world |-> "same", direct |-> direct, signed |-> signed, app |-> "running",
         socket |-> 0, status |-> "idle", proof |-> 0, suppliedBy |-> "none",
         diagnosed |-> "none", lastCommand |-> "none", lastProof |-> 0]
Open ==
    /\ s.status \in {"idle", "sent", "refused"} /\ s.socket < 2
    /\ s' = [s EXCEPT !.socket = @ + 1, !.status = "connected", !.proof = 0, !.suppliedBy = "none",
                       !.diagnosed = "none"]
ChangeListener(listener) ==
    /\ s.world = "same" /\ s.status # "proved"
    /\ s' = [s EXCEPT !.world = listener]
HostQuitsOrReopens ==
    /\ s' = [s EXCEPT !.app = IF @ = "running" THEN "closed" ELSE "running"]
Prove ==
    /\ s.status = "connected"
    /\ LET method == CASE s.world # "same" -> "none"
                          [] s.direct -> "direct"
                          [] s.app = "running" /\ s.signed -> "host"
                          [] OTHER -> "none"
       IN s' = IF method # "none"
               THEN [s EXCEPT !.status = "proved", !.proof = s.socket, !.suppliedBy = method]
               ELSE [s EXCEPT !.status = "refused", !.diagnosed = "reopen"]
FirstCommand ==
    /\ s.status = "proved" /\ s.proof = s.socket
    /\ s' = [s EXCEPT !.status = "sent", !.lastCommand = s.world, !.lastProof = s.proof]
Next == Open \/ (\E listener \in World \ {"same"} : ChangeListener(listener)) \/ HostQuitsOrReopens \/ Prove \/ FirstCommand
Spec == Init /\ [][Next]_s
ADBCommandRequiresProofOfItsOwnSocket ==
    s.status = "sent" => s.lastProof = s.socket /\ s.lastCommand = "same"
HostAssistanceRequiresSigning ==
    s.suppliedBy = "host" => s.signed /\ ~s.direct
RefusalWithholdsUsefulProofAndReportsReopen ==
    s.status = "refused" => s.proof = 0 /\ s.diagnosed = "reopen"
NoVerifiedDirectUseAfterQuit == ~(s.app = "closed" /\ s.status = "sent" /\ s.suppliedBy = "direct")
NoHostAssistedCommand == ~(s.status = "sent" /\ s.suppliedBy = "host")
NoReplacedListenerRefusalAfterSuccess ==
    ~(s.socket = 2 /\ s.status = "refused" /\ s.world = "replacement" /\ s.lastProof = 1)
NoUnprovableListenerAfterQuit ==
    ~(s.app = "closed" /\ ~s.direct /\ s.world = "same" /\ s.status = "refused")
====
