# Recall eval corpus — for `mix eval.recall`.
#
# Measures whether `Stacks.Books.ISBNResolver`'s query variants GENERATE the
# correct book among the OL/GB candidates (RECALL), isolated from the scoring /
# pick step that `mix eval.resolver` already covers. The resolver can only ever
# resolve to an ISBN that candidate generation returned, so a miss here is an
# upper bound on everything downstream.
#
# Each entry:
#   * :id            — stable identifier.
#   * :truth         — the CORRECT book as a clean %{title, author}. The recorder
#                      (`mix eval.recall --record`) resolves this to its canonical
#                      ISBN set once, so ISBNs are never hand-authored here.
#   * :signals       — what the VLM actually read: %{title, author, raw_text}.
#                      Equal to :truth for a baseline case; a near-miss for a
#                      stress case. nil title exercises the bag-of-words path.
#   * :known_failure — pin a currently-expected recall miss (xfail), set from a
#                      real `--record` run, never guessed. A pinned miss that
#                      starts passing is reported so the win can be locked in.
#   * :note          — why the case exists / what it probes.
#
# Baselines must recall; the stress cases probe specific generation gaps. The
# author-anchored broad query in `query_variants/3` (nil title → the author's
# whole catalogue) closes the near-miss class; the eval now guards it, so a
# regression that drops it turns the near-miss case red.
#
# ⚠ Recording caveat: Google Books can still rate-limit (429) during a `--record`
# run, so recall here is a conservative, OL-dominant lower bound. Re-record when GB
# cooperates to confirm the GB-dependent cases (e.g. `ocr_typo_belovd`'s fuzzy match).
# Set from a real `--record` run: recall is now 12/12, so nothing is pinned.

[
  # ── Baselines: clean reads of unambiguous books — recall MUST succeed ──
  %{
    id: "baseline_the_idiot",
    truth: %{title: "The Idiot", author: "Elif Batuman"},
    signals: %{title: "The Idiot", author: "Elif Batuman", raw_text: nil},
    known_failure: false,
    note: "clean read, distinctive author — the recall floor"
  },
  %{
    id: "baseline_beloved",
    truth: %{title: "Beloved", author: "Toni Morrison"},
    signals: %{title: "Beloved", author: "Toni Morrison", raw_text: nil},
    known_failure: false,
    note: "clean read, one-word title shared by many works — author must disambiguate recall"
  },
  %{
    id: "baseline_dune",
    truth: %{title: "Dune", author: "Frank Herbert"},
    signals: %{title: "Dune", author: "Frank Herbert", raw_text: nil},
    known_failure: false,
    note: "clean read, heavily reprinted — many editions in the candidate set"
  },
  %{
    id: "baseline_pachinko",
    truth: %{title: "Pachinko", author: "Min Jin Lee"},
    signals: %{title: "Pachinko", author: "Min Jin Lee", raw_text: nil},
    known_failure: false,
    note: "clean read"
  },
  %{
    id: "baseline_name_of_the_rose",
    truth: %{title: "The Name of the Rose", author: "Umberto Eco"},
    signals: %{title: "The Name of the Rose", author: "Umberto Eco", raw_text: nil},
    known_failure: false,
    note: "clean read, translated work (title is the English edition)"
  },

  # ── Stress cases: specific candidate-generation gaps ──
  %{
    id: "nearmiss_idiot_as_eitheror",
    truth: %{title: "The Idiot", author: "Elif Batuman"},
    signals: %{title: "Either/Or", author: "Elif Batuman", raw_text: nil},
    known_failure: false,
    note:
      "the research's canonical near-miss: the VLM returns the author's OTHER book. " <>
        "The author-anchored broad query (nil title → the author's whole catalogue) now " <>
        "recalls The Idiot despite every title-scoped variant missing — recall's job. " <>
        "Picking it over the title-matching wrong book is the scorer's separate concern"
  },
  %{
    id: "dropped_leading_the",
    truth: %{title: "The Name of the Rose", author: "Umberto Eco"},
    signals: %{title: "Name of the Rose", author: "Umberto Eco", raw_text: nil},
    known_failure: false,
    note: "dropped leading article — should still recall (stopword-insensitive search)"
  },
  %{
    id: "ocr_typo_belovd",
    truth: %{title: "Beloved", author: "Toni Morrison"},
    signals: %{title: "Belovd", author: "Toni Morrison", raw_text: nil},
    known_failure: false,
    note:
      "single-char OCR/VLM typo — OL/GB title search tolerates it and returns a Beloved-titled candidate, so recall succeeds"
  },
  %{
    id: "title_plus_subtitle_run_on",
    truth: %{title: "Sapiens", author: "Yuval Noah Harari"},
    signals: %{
      title: "Sapiens: A Brief History of Humankind",
      author: "Yuval Noah Harari",
      raw_text: nil
    },
    known_failure: false,
    note: "title and subtitle read as one string — the subtitle-strip variant should still recall"
  },
  %{
    id: "misspelled_author_surname",
    truth: %{title: "Dune", author: "Frank Herbert"},
    signals: %{title: "Dune", author: "Frank Hebert", raw_text: nil},
    known_failure: false,
    note: "author surname misread — the title-only variant should carry recall"
  },
  %{
    id: "cutoff_title_fragment",
    truth: %{title: "The Brothers Karamazov", author: "Fyodor Dostoevsky"},
    signals: %{title: "The Brothers", author: "Fyodor Dostoevsky", raw_text: nil},
    known_failure: false,
    note: "cover cut off mid-title — probes recall from a leading fragment + author"
  },
  %{
    id: "bag_of_words_no_title",
    truth: %{title: "Pachinko", author: "Min Jin Lee"},
    signals: %{
      title: nil,
      author: nil,
      raw_text: "PACHINKO MIN JIN LEE NATIONAL BOOK AWARD FINALIST A NOVEL"
    },
    known_failure: false,
    note: "no title line — the bag-of-words keyword query recalls a Pachinko-titled candidate"
  }
]
