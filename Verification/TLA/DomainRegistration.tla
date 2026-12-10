---- MODULE DomainRegistration ----
EXTENDS Naturals

VARIABLE s
Domain == "android-devices"
OldName == "Android Devices"
Name == "ADB Explorer"
Init == \E name \in {"none", OldName, Name}, hidden \in BOOLEAN :
    s = [registered |-> IF name = "none" THEN {} ELSE {Domain}, host |-> "closed",
         effect |-> "none", opens |-> 0, additions |-> 0,
         name |-> name, hidden |-> hidden,
         initialHidden |-> hidden,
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
Quit == /\ s.host \in {"running", "failed"}
        /\ s' = [s EXCEPT !.host = "closed", !.registered = {}, !.location = "none", !.name = "none", !.effect = "quit"]
Next == Launch \/ Register \/ Rename \/ Reuse \/ RegistrationFailure \/ OpenFinder \/ Quit
Spec == Init /\ [][Next]_s
OneStableDomain == s.registered \subseteq {Domain} /\ s.additions <= s.opens
RunningHasDomain == s.host = "running" => Domain \in s.registered
UsesProviderURL == s.location = "providerURL" => Domain \in s.registered
KeepsExistingState ==
    /\ s.host = "running" => s.name = Name
    /\ s.effect \in {"rename", "reuse"} => s.hidden = s.initialHidden /\ s.additions = 0
QuitClearsDomain == s.effect = "quit" => s.registered = {}
NoReusedDomain == s.effect # "reuse"
NoPostQuitRegistration == ~(s.opens = 2 /\ s.effect = "add")
NoFinderOpen == s.location = "none"
NoRenamedDomain == s.effect # "rename"
====
