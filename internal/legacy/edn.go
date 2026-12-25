package legacy

import (
	"errors"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	// maxDepth is far above what the application wrote.
	maxDepth = 32
	// entrySpace qualified the fields of an entry in the first application.
	entrySpace = "fintrack.specs/"
	// noSpace marks an unqualified name inside a qualified map.
	noSpace = "_/"

	nilWord    = "nil"
	delimiters = "()[]{}\";"
)

var errSyntax = errors.New("invalid syntax")

// readEDN reads the subset of EDN that the first application wrote: maps,
// vectors, lists, text, numbers, keywords and tagged identifiers.
func readEDN(content string) (*node, error) {
	r := ednReader{content: content}
	root, err := r.value(0)
	if err != nil {
		return nil, fmt.Errorf("byte %d: %w", r.position, err)
	}
	r.skipBlank()
	if r.position != len(content) {
		return nil, fmt.Errorf("byte %d: %w: more than one value", r.position, errSyntax)
	}
	return root, nil
}

type ednReader struct {
	content  string
	position int
}

func (r *ednReader) value(depth int) (*node, error) {
	if depth > maxDepth {
		return nil, fmt.Errorf("%w: too deep", errSyntax)
	}
	r.skipBlank()
	switch r.peek() {
	case '{':
		return r.object("", depth)
	case '[':
		return r.list(']', depth)
	case '(':
		return r.list(')', depth)
	case '"':
		text, err := r.quoted()
		return &node{kind: scalar, text: text}, err
	case '#':
		return r.tagged(depth)
	}
	word := r.word()
	switch word {
	case "":
		return nil, fmt.Errorf("%w: value expected", errSyntax)
	case nilWord:
		return &node{}, nil
	}
	return &node{kind: scalar, text: fieldName(word, "")}, nil
}

// tagged reads #uuid "..." as its text, and #:space{...} as a map whose names
// share a space.
func (r *ednReader) tagged(depth int) (*node, error) {
	r.position++
	word := r.word()
	if space, isMap := strings.CutPrefix(word, ":"); isMap && r.peek() == '{' {
		return r.object(space+"/", depth)
	}
	if word == "" {
		return nil, fmt.Errorf("%w: tag expected", errSyntax)
	}
	return r.value(depth + 1)
}

func (r *ednReader) object(space string, depth int) (*node, error) {
	r.position++
	result := &node{kind: object, fields: make(map[string]node)}
	for {
		r.skipBlank()
		if r.peek() == '}' {
			r.position++
			return result, nil
		}
		name, err := r.name(space)
		if err != nil {
			return nil, err
		}
		value, err := r.value(depth + 1)
		if err != nil {
			return nil, err
		}
		result.fields[name] = *value
	}
}

// name reads the key of a map: a keyword, or a text.
func (r *ednReader) name(space string) (string, error) {
	if r.peek() == '"' {
		return r.quoted()
	}
	word := r.word()
	if word == "" {
		return "", fmt.Errorf("%w: name expected", errSyntax)
	}
	return fieldName(word, space), nil
}

func (r *ednReader) list(end byte, depth int) (*node, error) {
	r.position++
	result := &node{kind: list}
	for {
		r.skipBlank()
		if r.peek() == end {
			r.position++
			return result, nil
		}
		item, err := r.value(depth + 1)
		if err != nil {
			return nil, err
		}
		result.items = append(result.items, *item)
	}
}

func (r *ednReader) quoted() (string, error) {
	r.position++
	var text strings.Builder
	for r.position < len(r.content) {
		letter := r.content[r.position]
		r.position++
		switch letter {
		case '"':
			return text.String(), nil
		case '\\':
			escaped, err := r.escaped()
			if err != nil {
				return "", err
			}
			text.WriteByte(escaped)
		default:
			text.WriteByte(letter)
		}
	}
	return "", fmt.Errorf("%w: text without an end", errSyntax)
}

func (r *ednReader) escaped() (byte, error) {
	letter := r.peek()
	r.position++
	switch letter {
	case '"', '\\':
		return letter, nil
	case 'n':
		return '\n', nil
	case 't':
		return '\t', nil
	case 'r':
		return '\r', nil
	case 'b':
		return '\b', nil
	case 'f':
		return '\f', nil
	}
	return 0, fmt.Errorf("%w: unknown escape", errSyntax)
}

// word reads up to the next blank or delimiter.
func (r *ednReader) word() string {
	start := r.position
	for r.position < len(r.content) {
		letter, size := utf8.DecodeRuneInString(r.content[r.position:])
		if isBlank(letter) || strings.ContainsRune(delimiters, letter) {
			break
		}
		r.position += size
	}
	return r.content[start:r.position]
}

func (r *ednReader) skipBlank() {
	for r.position < len(r.content) {
		letter, size := utf8.DecodeRuneInString(r.content[r.position:])
		if !isBlank(letter) {
			return
		}
		r.position += size
	}
}

// peek returns the next byte, or zero at the end.
func (r *ednReader) peek() byte {
	if r.position >= len(r.content) {
		return 0
	}
	return r.content[r.position]
}

func isBlank(letter rune) bool {
	return letter == ',' || unicode.IsSpace(letter)
}

// fieldName drops what qualifies a keyword: ":orcamentos/por-mes" becomes
// "orcamentos-por-mes", as the second application spells it.
func fieldName(word, space string) string {
	name, isKeyword := strings.CutPrefix(word, ":")
	if !isKeyword {
		return word
	}
	if unqualified, found := strings.CutPrefix(name, noSpace); found {
		name = unqualified
	} else {
		name = space + name
	}
	return strings.ReplaceAll(strings.TrimPrefix(name, entrySpace), "/", "-")
}
