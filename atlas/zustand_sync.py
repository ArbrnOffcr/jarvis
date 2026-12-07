"""Gemeinsame Zustandsdateien (iCloud, beide Macs) ohne verlorene Änderungen speichern.

Problem: Wer eine Zustandsdatei liest, eine Weile arbeitet und dann die GANZE Datei schreibt, überschreibt alles,
was ein anderer Thread oder der andere Mac in der Zwischenzeit eingetragen hat („lost update“).

Lösung: Drei-Wege-Abgleich. Beim Lesen wird der Stand gemerkt (Basis). Beim Speichern wird die Datei frisch
gelesen; übernommen wird nur, was DIESER Aufrufer gegenüber der Basis geändert hat – alles andere kommt aus der
aktuellen Datei. Gelöschte Schlüssel bleiben gelöscht, neue Einträge des anderen bleiben erhalten."""
import copy
import os
import threading
from contextlib import contextmanager

_FEHLT = object()
_SPERREN: dict[str, threading.RLock] = {}
_SPERREN_LOCK = threading.Lock()


class Zustand(dict):
    """dict mit gemerkter Basis (Stand beim Lesen)."""
    basis = None


def mit_basis(z: dict) -> Zustand:
    out = z if isinstance(z, Zustand) else Zustand(z)
    out.basis = copy.deepcopy(dict(out))
    return out


def mergen(b, o, t):
    """b = Basis, o = unsere Fassung, t = aktuelle Datei. Rückgabe: zusammengeführter Wert (_FEHLT = löschen).
    Dicts werden in o selbst geändert (Verweise des Aufrufers bleiben gültig)."""
    if isinstance(o, dict) and isinstance(t, dict):
        bb = b if isinstance(b, dict) else {}
        for k in set(o) | set(t) | set(bb):
            v = mergen(bb.get(k, _FEHLT), o.get(k, _FEHLT), t.get(k, _FEHLT))
            if v is _FEHLT:
                o.pop(k, None)
            else:
                o[k] = v
        return o
    if _gleich(o, b):                                   # wir haben nichts geändert → aktueller Stand gilt
        return t
    if _gleich(t, b):                                   # nur wir haben geändert
        return o
    if isinstance(o, list) and isinstance(t, list):     # beide geändert: Neues des anderen anhängen
        bl = b if isinstance(b, list) else []
        return o + [x for x in t if x not in bl and x not in o]
    return o                                            # echter Konflikt: die jüngere Absicht (unsere) gewinnt


def _gleich(a, b) -> bool:
    if a is _FEHLT or b is _FEHLT:
        return a is b
    return a == b


def sperre(name: str) -> threading.RLock:
    with _SPERREN_LOCK:
        return _SPERREN.setdefault(name, threading.RLock())


@contextmanager
def dateisperre(pfad):
    """Sperre über Prozesse auf DIESEM Mac (Dienst, Kommandozeile, Tests)."""
    f = None
    try:
        import fcntl
        pfad.parent.mkdir(parents=True, exist_ok=True)
        f = open(pfad, "a+")
        fcntl.flock(f, fcntl.LOCK_EX)
    except (OSError, ImportError):
        f = None
    try:
        yield
    finally:
        if f is not None:
            try:
                import fcntl
                fcntl.flock(f, fcntl.LOCK_UN)
            except (OSError, ImportError):
                pass
            f.close()
