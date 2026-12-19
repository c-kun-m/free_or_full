package harness

import "errors"

var evidenceVariants = []string{"A", "B1", "B2"}

func transformEvidence(variant, query, history string, items []string, lookup lookupFacts) ([]string, []string, error) {
	switch variant {
	case "A":
		return items, items, nil
	case "B1":
		return items, selectEvidence(query, items), nil
	case "B2":
		return rankedEvidence(query, history, items, lookup)
	default:
		return nil, nil, errors.New("unknown selector")
	}
}
