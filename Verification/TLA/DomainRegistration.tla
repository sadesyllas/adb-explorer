---- MODULE DomainRegistration ----
EXTENDS Naturals

VARIABLE s
Domain == "android-devices"
OldName == "Android Devices"
Name == "ADB Explorer"
Init == \E legacy, hidden \in BOOLEAN :
    s = [registered |-> IF legacy THEN {Domain} ELSE {}, host |-> "closed",
         effect |-> "none", callbacks |-> 0, opens |-> 0, additions |-> 0,
         name |-> IF legacy THEN OldName ELSE "none", hidden |-> hidden,
         cachedState |-> legacy, initialCache |-> legacy, initialHidden |-> hidden,
         location |-> "none"]
Launch == /\ s.host = "closed" /\ s.opens < 2
          /\ s' = [s EXCEPT !.host = "checking", !.opens = @ + 1, !.effect = "none"]
Register == /\ s.host = "checking" /\ Domain \notin s.registered
            /\ s' = [s EXCEPT !.registered = @ \cup {Domain}, !.additions = @ + 1,
                              !.host = "running", !.effect = "add", !.name = Name]
Rename == /\ s.host = "checking" /\ Domain \in s.registered /\ s.name # Name
          /\ s' = [s EXCEPT !.name = Name, !.host = "running", !.effect = "rename"]
Reuse == /\ s.host = "checking" /\ Domain \in s.registered /\ s.name = Name
         /\ s' = [s EXCEPT !.host = "running", !.effect = "reuse"]
RegistrationFailure == /\ s.host = "checking"
                       /\ s' = [s EXCEPT !.host = "failed", !.effect = "error"]
OpenFinder == /\ s.host = "running" /\ s.location = "none"
              /\ s' = [s EXCEPT !.location = "providerURL"]
Quit == /\ s.host \in {"running", "failed"} /\ s' = [s EXCEPT !.host = "closed"]
UncachedProviderCallback ==
    /\ s.host = "closed" /\ Domain \in s.registered /\ s.callbacks = 0
    /\ s' = [s EXCEPT !.callbacks = 1]
Next == Launch \/ Register \/ Rename \/ Reuse \/ RegistrationFailure \/ OpenFinder \/ Quit \/ UncachedProviderCallback
Spec == Init /\ [][Next]_s
OneStableDomain == s.registered \subseteq {Domain} /\ s.additions <= 1
RunningHasDomain == (s.host = "running" \/ s.callbacks > 0) => Domain \in s.registered
UsesProviderURL == s.location = "providerURL" => Domain \in s.registered
KeepsExistingState ==
    /\ s.host = "running" => s.name = Name
    /\ s.initialCache => s.cachedState /\ s.hidden = s.initialHidden /\ s.additions = 0
NoReusedDomain == s.effect # "reuse"
NoPostQuitCallback == s.callbacks = 0
NoFinderOpen == s.location = "none"
NoRenamedDomain == s.effect # "rename"
====
