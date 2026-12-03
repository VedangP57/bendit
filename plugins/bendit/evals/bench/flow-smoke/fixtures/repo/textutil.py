"""Small text helpers."""


def title_case(text):
    """Capitalise the first letter of each word, and join the words with one space."""
    return " ".join(word[:1].upper() + word[1:] for word in text.split())
