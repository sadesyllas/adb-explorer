---- MODULE InterruptedWrite ----
EXTENDS Naturals, FiniteSets, Sequences

CONSTANT Control
VARIABLE s
Phones == {"intended", "otherPhone"}

Init ==
    s = [phase |-> "idle", attached |-> "intended", bound |-> "none", requests |-> <<>>,
         started |-> <<>>, refused |-> 0, ownedStages |-> {}, otherStage |-> TRUE, writtenTo |-> {}]

NewRequest ==
    /\ s.phase \in {"idle", "failed", "unconfirmed"} /\ Len(s.requests) < 2
    /\ s' = [s EXCEPT !.requests = Append(@, s.attached), !.phase = "requested"]

StartWrite ==
    /\ s.phase = "requested"
    /\ LET id == Len(s.requests)
       IN s' = IF s.attached = "intended" /\ s.requests[id] = s.attached
               THEN [s EXCEPT !.phase = "stage", !.bound = s.attached, !.started = Append(@, id),
                               !.ownedStages = @ \cup {id}]
               ELSE [s EXCEPT !.phase = "failed", !.refused = id]

Publish ==
    /\ s.phase = "stage" /\ s.bound = s.attached
    /\ s' = [s EXCEPT !.phase = "awaiting", !.writtenTo = @ \cup {s.attached}]

Disconnect ==
    /\ s.attached # "none"
    /\ s' = [s EXCEPT !.attached = "none",
                       !.phase = CASE @ \in {"stage", "requested"} -> "failed"
                                      [] @ = "awaiting" -> "unconfirmed"
                                      [] OTHER -> @]

Reconnect(phone) ==
    /\ s.attached = "none"
    /\ s' = IF Control = "replayOnReconnect" /\ phone = "intended" /\ s.phase = "failed" /\ Len(s.started) \in 1..2
            THEN [s EXCEPT !.attached = phone, !.phase = "stage", !.started = Append(@, s.started[Len(s.started)])]
            ELSE [s EXCEPT !.attached = phone]

Acknowledge ==
    /\ s.phase = "awaiting"
    /\ s' = [s EXCEPT !.phase = "succeeded", !.ownedStages = @ \ {s.started[Len(s.started)]}]

Cleanup ==
    /\ s.phase \in {"failed", "unconfirmed"} /\ Len(s.started) > 0 /\ s.attached = s.bound
    /\ s' = [s EXCEPT !.ownedStages = @ \ {s.started[Len(s.started)]}]

Next == NewRequest \/ StartWrite \/ Publish \/ Disconnect \/ (\E p \in Phones : Reconnect(p)) \/ Acknowledge \/ Cleanup
Spec == Init /\ [][Next]_s

OnlyIntendedDeviceMutated == s.writtenTo \subseteq {"intended"}
UnrelatedStageSurvives == s.otherStage
ReplayRequiresAnExplicitNewRequest ==
    /\ \A i \in 1..Len(s.started) : s.started[i] \in 1..Len(s.requests)
    /\ \A i, j \in 1..Len(s.started) : i # j => s.started[i] # s.started[j]

NoReconnectWithoutRequest ==
    ~(s.attached = "intended" /\ s.phase = "failed" /\ s.started = <<1>> /\ s.requests = <<"intended">>)
NoReplacementRefusal == ~(s.attached = "otherPhone" /\ s.requests = <<"intended", "otherPhone">> /\ s.started = <<1>> /\ s.refused = 2)
NoConfirmedRetry == ~(s.started = <<1, 2>> /\ s.phase = "succeeded")
NoUnreachableLeftover == ~(s.phase = "failed" /\ s.attached = "none" /\ s.ownedStages # {})
====
