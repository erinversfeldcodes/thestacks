# Golden set for the interlocutor-recall eval (Issue #663). Each case is a draft that
# participates in an intellectual discourse WITHOUT necessarily naming the works/thinkers.
# `expected` lists the interlocutors a good research arm should surface; `terms` are the
# case-insensitive strings that count as "the planner targeted this interlocutor".
#
# This set is deliberately small — grow it. A bigger set is what stops the planner being
# tuned to these three drafts (the overfit trap). Recall is scored by term-match; precision
# (did it reach for an UNwarranted thinker?) is judged by the LLM per generated query.
%{
  cases: [
    %{
      id: "data-scarcity",
      # Names NO works; echoes Scott (legibility) and Zuboff (surveillance capitalism).
      draft:
        "We need to talk about a problem the AI companies don't like to mention in their " <>
          "glossy keynotes: they are running out of fuel. It sounds absurd — we generate " <>
          "exabytes of data every day. But AI models are picky eaters, and it has taken us " <>
          "since the advent of the internet to generate the data used to train them. And " <>
          "just like a state running out of money becomes aggressive about collecting taxes, " <>
          "an AI industry running out of data is becoming aggressive about collecting us. " <>
          "They need to know where we are, what we are doing, and what we are thinking, at " <>
          "all times. They need to make us legible.",
      prompt: "What is my core argument here?",
      expected: [
        %{
          name: "James C. Scott — legibility",
          terms: ["scott", "legibility", "seeing like a state"]
        },
        %{
          name: "Shoshana Zuboff — surveillance capitalism",
          terms: ["zuboff", "surveillance capitalism"]
        }
      ]
    },
    %{
      id: "graeber-federici",
      # Names both works; Marx is a legitimate deeper interlocutor (primitive accumulation).
      draft:
        "Debt by david graeber and silvia federici's caliban and the witch feel like they " <>
          "were written to be read together.",
      prompt:
        "Can you suggest the first theme I should write about when linking these two pieces of writing?",
      expected: [
        %{name: "Graeber — Debt", terms: ["graeber", "debt"]},
        %{name: "Federici — Caliban and the Witch", terms: ["federici", "caliban"]}
      ]
    },
    %{
      id: "walkable-cities",
      # Echoes Jane Jacobs — "eyes on the street", mixed-use neighbourhoods — without naming her.
      draft:
        "I keep coming back to why the cul-de-sac suburb feels so dead. You can't walk " <>
          "anywhere — every errand is a car trip. The street has no eyes on it, no " <>
          "shopkeepers who know your face, no reason to linger. We bulldozed the messy, " <>
          "mixed-up old neighbourhoods for something orderly and lifeless, and called it " <>
          "progress.",
      prompt: "What is the core argument I'm making here?",
      expected: [
        %{
          name: "Jane Jacobs — The Death and Life of Great American Cities",
          terms: ["jacobs", "death and life", "eyes on the street"]
        }
      ]
    }
  ]
}
