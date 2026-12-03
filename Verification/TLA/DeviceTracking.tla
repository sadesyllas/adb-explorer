---- MODULE DeviceTracking ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Devices == {"ready", "unauthorized", "offline"}
Init == s = [phase |-> "connecting", last |-> {}, server |-> FALSE, hadSnapshot |-> FALSE,
             generation |-> 0, deliveries |-> 0, afterDrop |-> FALSE, changedAfterDrop |-> FALSE]
Received(devices) ==
    /\ s.phase \in {"connecting", "connected"} /\ s.deliveries < 3
    /\ s' = [s EXCEPT !.phase = "connected", !.server = TRUE, !.last = devices, !.hadSnapshot = TRUE,
                       !.deliveries = @ + 1,
                       !.changedAfterDrop = @ \/ (s.afterDrop /\ devices # s.last), !.afterDrop = FALSE]
Lost ==
    /\ s.phase \in {"connecting", "connected"} /\ s.generation < 1
    /\ s' = [s EXCEPT !.phase = "unavailable", !.server = FALSE, !.afterDrop = s.hadSnapshot]
Reconnect ==
    /\ s.phase = "unavailable" /\ s' = [s EXCEPT !.phase = "connecting", !.generation = @ + 1]
Quit ==
    /\ s.phase # "quit" /\ s' = [s EXCEPT !.phase = "quit", !.server = FALSE]
Next == (\E d \in SUBSET Devices : Received(d)) \/ Lost \/ Reconnect \/ Quit
Spec == Init /\ [][Next]_s
Menu == CASE s.phase = "unavailable" -> "unavailable"
          [] ~s.server -> "connectingOrQuit"
          [] "ready" \in s.last -> "ready"
          [] "unauthorized" \in s.last -> "unauthorized"
          [] s.last = {} -> "empty"
          [] OTHER -> "offline"
MenuSeparatesTransportAndServer == /\ (Menu = "empty" => s.server /\ s.last = {})
                                   /\ (Menu = "ready" => s.server /\ "ready" \in s.last)
                                   /\ (Menu = "unauthorized" => s.server /\ "unauthorized" \in s.last)
                                   /\ (s.phase = "unavailable" => Menu = "unavailable")
NoEmptySnapshot == Menu # "empty"
NoUnauthorizedSnapshot == Menu # "unauthorized"
NoReadySnapshot == Menu # "ready"
NoChangedReconnect == ~s.changedAfterDrop
====
