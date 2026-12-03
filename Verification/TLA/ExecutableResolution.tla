---- MODULE ExecutableResolution ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Locations == {"sdkEnv", "sdkHome", "brewLink", "path", "saved"}
Ordered == <<"sdkEnv", "sdkHome", "brewLink", "path", "saved">>
ValidLocation(i, found) == Ordered[i] \in found
First(found) ==
    LET matches == {i \in 1..Len(Ordered) : ValidLocation(i, found)}
    IN IF matches = {} THEN "none" ELSE Ordered[CHOOSE i \in matches : \A j \in matches : i <= j]
Init == \E found \in SUBSET Locations, alive \in BOOLEAN :
    s = [found |-> found, listener |-> alive, target |-> "requestedPort", phase |-> "idle",
         executable |-> "none", launches |-> 0, didPick |-> FALSE]
Discover ==
    /\ s.phase = "idle" /\ s' = [s EXCEPT !.phase = "discovered"]
RequestStart ==
    /\ s.phase \in {"idle", "discovered"}
    /\ s' = [s EXCEPT !.phase = "checking", !.executable = First(s.found)]
AlreadyRunning ==
    /\ s.phase = "checking" /\ s.listener /\ s' = [s EXCEPT !.phase = "ready"]
ResolveAndStart ==
    /\ s.phase = "checking" /\ ~s.listener
    /\ s' = IF s.executable = "none"
             THEN [s EXCEPT !.phase = "picker"]
             ELSE [s EXCEPT !.phase = "ready", !.launches = @ + 1]
Choose(valid) ==
    /\ s.phase = "picker" /\ ~s.didPick
    /\ s' = IF valid
             THEN [s EXCEPT !.phase = "checking", !.didPick = TRUE, !.found = @ \cup {"saved"}, !.executable = "saved"]
             ELSE [s EXCEPT !.phase = "invalid", !.didPick = TRUE]
Next == Discover \/ RequestStart \/ AlreadyRunning \/ ResolveAndStart \/ (\E valid \in BOOLEAN : Choose(valid))
Spec == Init /\ [][Next]_s
PickerRequiresRequestedMissingExecutable ==
    s.phase = "picker" => s.found = {} /\ s.executable = "none" /\ s.launches = 0 /\ ~s.listener
StartUsesFirstExecutableAtRequestedPort ==
    s.launches > 0 => s.executable = First(s.found) /\ s.executable \in Locations /\ s.target = "requestedPort"
NoBrewSymlinkStart == ~(s.launches = 1 /\ s.executable = "brewLink")
NoSDKWithoutPath == ~(s.launches = 1 /\ s.executable = "sdkHome" /\ "path" \notin s.found)
NoPickerRetry == ~(s.didPick /\ s.launches = 1)
NoHealthyWithoutExecutable == ~(s.phase = "ready" /\ s.listener /\ s.found = {})
====
