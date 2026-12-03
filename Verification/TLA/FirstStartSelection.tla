---- MODULE FirstStartSelection ----
EXTENDS Naturals, FiniteSets

VARIABLE s

Ports == {"5037", "15419"}
NoPort == "none"
Attempts == 1..2
Request(port, kind, phase) == [port |-> port, kind |-> kind, phase |-> phase, reuse |-> "none"]
Reply(port, generation) == [port |-> port, generation |-> generation]
NoReply == Reply(NoPort, 0)
Init ==
    \E saved \in Ports \cup {NoPort} :
        s = [selected |-> saved, saved |-> saved, running |-> {},
             startup |-> [i \in Attempts |-> Request(NoPort, "none", "unused")],
             row |-> NoPort, generation |-> 0, pending |-> NoReply, published |-> NoReply,
             rowCommitted |-> FALSE, discarded |-> FALSE, reloaded |-> FALSE]

Select(port) ==
    [s EXCEPT !.selected = port, !.saved = port, !.generation = @ + 1,
              !.published = NoReply]

Start(i, port, kind) ==
    /\ s.startup[i].phase = "unused"
    /\ \A j \in Attempts : s.startup[j].port # port \/
           s.startup[j].phase \notin {"pending", "needsVerification"}
    /\ LET phase == IF port \in s.running THEN "alreadyRunning" ELSE "pending"
       IN s' = [s EXCEPT !.startup[i] = Request(port, kind, phase)]

ProcessResult(i, result) ==
    LET request == s.startup[i]
        port == request.port
        succeeded == result \in {"started", "reused"}
    IN /\ request.phase = "pending"
       /\ result = "reused" => port \in s.running
       /\ result = "started" => port \notin s.running
       /\ s' = [s EXCEPT
                    !.running = IF result = "started" THEN @ \cup {port} ELSE @,
                    !.startup[i].reuse =
                        IF result # "reused" THEN "none"
                        ELSE IF @ = "rowWhilePending" THEN "reusedAfterRow" ELSE "reused",
                    !.startup[i].phase =
                        IF succeeded /\ request.kind = "menu"
                        THEN "needsVerification"
                        ELSE IF succeeded THEN "backgroundStarted" ELSE result]

FinishVerification(i) ==
    LET request == s.startup[i]
        eligible == s.selected = NoPort /\ request.port \in s.running
        base == IF eligible THEN Select(request.port) ELSE s
    IN /\ request.phase = "needsVerification"
       /\ s.selected # NoPort \/ s.row = NoPort
       /\ s' = [base EXCEPT !.startup[i].phase =
                    IF eligible THEN "selected"
                    ELSE IF s.selected = NoPort THEN "unverified"
                    ELSE IF s.rowCommitted THEN "rowWon" ELSE "ignored"]

CancelVerification(i) ==
    /\ s.startup[i].phase = "needsVerification"
    /\ s' = [s EXCEPT !.startup[i].phase = "verificationCancelled"]

Discover(port) ==
    /\ port \notin s.running
    /\ s' = [s EXCEPT !.running = @ \cup {port}]

ListenerExits(port) ==
    /\ port \in s.running
    /\ s' = [s EXCEPT !.running = @ \ {port},
                       !.published = IF @.port = port THEN NoReply ELSE @]

ClickRow(port) ==
    /\ port # s.selected /\ port \in s.running /\ s.row = NoPort /\ s.generation < 2
    /\ s' = [s EXCEPT !.row = port]

FinishRow ==
    LET verified == s.row \in s.running
        base == IF verified THEN Select(s.row) ELSE s
    IN /\ s.row \in Ports
       /\ s' = [base EXCEPT !.row = NoPort, !.rowCommitted = @ \/ verified,
                            !.startup = [i \in Attempts |->
                                LET request == s.startup[i]
                                IN IF verified /\ request.phase = "pending" /\ request.port \in s.running
                                   THEN [request EXCEPT !.reuse = "rowWhilePending"] ELSE request]]

EnableInitialRecovery ==
    /\ s.selected = NoPort /\ s.running = {}
    /\ s' = Select("5037")

CaptureTrackerReply ==
    /\ s.selected \in s.running /\ s.pending = NoReply
    /\ s' = [s EXCEPT !.pending = Reply(s.selected, s.generation)]

DeliverTrackerReply ==
    LET current == s.pending = Reply(s.selected, s.generation) /\ s.selected \in s.running
    IN /\ s.pending # NoReply
       /\ s' = [s EXCEPT !.pending = NoReply, !.discarded = @ \/ s.pending.generation # s.generation,
                         !.published = IF current THEN s.pending ELSE @]

Relaunch ==
    /\ ~s.reloaded /\ s.row = NoPort /\ s.pending = NoReply
    /\ \A i \in Attempts : s.startup[i].phase \notin {"pending", "needsVerification"}
    /\ s' = [s EXCEPT !.selected = s.saved, !.published = NoReply, !.reloaded = TRUE]

Next ==
    \/ \E i \in Attempts, port \in Ports, kind \in {"menu", "background"} : Start(i, port, kind)
    \/ \E i \in Attempts, outcome \in {"started", "reused", "failed", "cancelled"} :
         ProcessResult(i, outcome)
    \/ \E i \in Attempts : FinishVerification(i) \/ CancelVerification(i)
    \/ \E port \in Ports : Discover(port) \/ ListenerExits(port) \/ ClickRow(port)
    \/ FinishRow \/ EnableInitialRecovery \/ CaptureTrackerReply \/ DeliverTrackerReply \/ Relaunch

Spec == Init /\ [][Next]_s

SelectionIsPersisted == s.selected = s.saved /\ s.selected \in Ports \cup {NoPort}
PublishedReplyIsCurrent ==
    s.published # NoReply => s.published = Reply(s.selected, s.generation) /\ s.selected \in s.running

StartupFinishesSafely ==
    [] [\A i \in Attempts :
        LET before == s.startup[i]
            after == s'.startup[i]
        IN /\ (before.phase = "pending" /\ after.phase # "pending") => s'.selected = s.selected
           /\ (before.phase = "unused" /\ after.phase = "alreadyRunning") => s'.selected = s.selected
           /\ (before.phase = "needsVerification" /\ after.phase # "needsVerification") =>
                IF s.selected = NoPort /\ before.port \in s.running /\ after.phase # "verificationCancelled"
                THEN /\ s.row = NoPort /\ s'.selected = before.port
                     /\ after.phase = "selected" /\ s'.generation = s.generation + 1
                     /\ s'.published = NoReply
                ELSE s'.selected = s.selected]_s

NoDefaultStartWithPublishedDevice ==
    ~(s.published.port = "5037" /\ \E i \in Attempts :
        s.startup[i] = Request("5037", "menu", "selected"))
NoAlternateStartAndRelaunch ==
    ~(s.reloaded /\ s.selected = "15419" /\ s.generation = 1 /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "selected"))
NoSavedDefaultPreserved ==
    ~(s.selected = "5037" /\ s.generation = 0 /\ "5037" \notin s.running /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "ignored"))
NoFailedOrCancelledStart ==
    ~(s.selected = NoPort /\ s.startup[1].phase = "failed" /\ s.startup[2].phase = "cancelled")
NoAlreadyRunningStart ==
    ~(s.selected = NoPort /\ \E i \in Attempts :
        s.startup[i] = Request("5037", "menu", "alreadyRunning"))
NoCompetingStartWithPublishedDevice ==
    ~(s.published.port = "15419" /\ \E i \in Attempts :
        s.startup[i] = [Request("15419", "menu", "selected") EXCEPT !.reuse = "reused"])
NoCompetingStartWithPendingRow ==
    ~(s.selected = NoPort /\ s.row = "5037" /\ \E i \in Attempts :
        s.startup[i] = [Request("15419", "menu", "needsVerification") EXCEPT !.reuse = "reused"])
NoCompetingStartWithInterveningRow ==
    ~(s.selected = "5037" /\ s.published.port = "5037" /\ \E i \in Attempts :
        s.startup[i] = [Request("15419", "menu", "rowWon") EXCEPT !.reuse = "reusedAfterRow"])
NoLostListenerBeforeSelection ==
    ~(s.selected = NoPort /\ "15419" \notin s.running /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "unverified"))
NoCancelledVerification ==
    ~(s.selected = NoPort /\ "15419" \in s.running /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "verificationCancelled"))
NoPendingRowRace ==
    ~(s.selected = NoPort /\ s.row = "5037" /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "needsVerification"))
NoRowWinAfterStart ==
    ~(s.selected = "5037" /\ s.generation = 1 /\ s.rowCommitted /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "rowWon"))
NoOverlappingStartsWithSecondWinner ==
    ~(s.selected = "15419" /\ s.startup[1] = Request("5037", "menu", "needsVerification")
                         /\ s.startup[2] = Request("15419", "menu", "selected"))
NoBackgroundStartWithoutSelection ==
    ~(s.selected = NoPort /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "background", "backgroundStarted"))
NoStaleReplyAfterSwitch ==
    ~(s.discarded /\ s.selected = "5037" /\ s.published.port = "5037" /\ \E i \in Attempts :
        s.startup[i] = Request("15419", "menu", "selected"))
====
