package identity

import (
	"errors"
	"fmt"
	"strings"
)

// minFamilySize is the holder and one more person.
const minFamilySize = 2

// ErrInvalidFamily reports a family that nobody could belong to. It never repeats
// an address: settings that fail end up in the log.
var ErrInvalidFamily = errors.New("invalid family")

// Families tells who shares the data of someone else. Only who runs the platform
// decides it: no request can join a family. The zero value has none.
type Families struct {
	holders map[string]string // address of each person: address of the holder
}

// ParseFamilies reads one family per line, with the addresses separated by commas
// or spaces. The first one is the holder: everyone else uses the data of the
// holder in place of their own.
//
// The error joins one [ErrInvalidFamily] per line that has a single person, an
// address that is not one, or someone who is already in a family.
func ParseFamilies(text string) (Families, error) {
	lines := strings.Split(text, "\n")
	holders := make(map[string]string, minFamilySize*len(lines))
	var problems []error // nil on purpose: almost always empty
	for index, line := range lines {
		members := strings.FieldsFunc(line, isSeparator)
		if len(members) == 0 {
			continue
		}
		if !addFamily(holders, members) {
			problems = append(problems, fmt.Errorf("%w: line %d", ErrInvalidFamily, index+1))
		}
	}
	if len(problems) > 0 {
		return Families{}, errors.Join(problems...)
	}
	return Families{holders: holders}, nil
}

// Join gives a person the data of their family, if they have one.
func (f Families) Join(person Person) Person {
	holder, isMember := f.holders[person.Email]
	if !isMember {
		return person
	}
	return Person{Owner: ownerOf(holder), Email: person.Email, Shared: true}
}

func addFamily(holders map[string]string, members []string) bool {
	if len(members) < minFamilySize {
		return false
	}
	holder, _ := parseEmail(members[0])
	for _, member := range members {
		email, isValid := parseEmail(member)
		if _, isTaken := holders[email]; !isValid || isTaken {
			return false
		}
		holders[email] = holder
	}
	return true
}

func isSeparator(letter rune) bool {
	return letter == ',' || letter == ' ' || letter == '\t' || letter == '\r'
}
