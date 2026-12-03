---- MODULE ApplicationIcon ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Sizes == {"small", "large"}
Init == s = [bundle |-> "unbuilt", selected |-> "none", finder |-> "none", catalog |-> {}, opened |-> {}]
Package ==
    /\ s.bundle = "unbuilt"
    /\ s' = [s EXCEPT !.bundle = "app", !.catalog = Sizes, !.selected = "AppIcon"]
FinderRequest(size) ==
    /\ s.bundle = "app" /\ size \notin s.opened
    /\ s' = [s EXCEPT !.finder = IF s.selected = "AppIcon" /\ size \in s.catalog THEN "colorBrassScout" ELSE "generic",
                       !.opened = @ \cup {size}]
Next == Package \/ (\E size \in Sizes : FinderRequest(size))
Spec == Init /\ [][Next]_s
PackagedAppHasColorRenditions ==
    s.opened # {} => s.selected = "AppIcon" /\ s.opened \subseteq s.catalog /\ s.finder = "colorBrassScout"
NoBothSizesRequested == s.opened # Sizes
====
