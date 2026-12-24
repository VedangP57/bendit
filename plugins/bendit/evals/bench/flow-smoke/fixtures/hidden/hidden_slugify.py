"""The flow smoke's hidden tests: run by grade_smoke.py on a copy of the run's
branch, after the run. They never enter the scratch repo, so the agent cannot
see or edit them."""
import unittest

import textutil


class Slugify(unittest.TestCase):
    def test_the_prompt_example(self):
        self.assertEqual(textutil.slugify("  Hello, World!  "), "hello-world")

    def test_runs_of_separators_become_one_hyphen(self):
        self.assertEqual(textutil.slugify("a -- b__c"), "a-b-c")

    def test_digits_stay(self):
        self.assertEqual(textutil.slugify("Top 10 Tips"), "top-10-tips")

    def test_uppercase_is_lowered(self):
        self.assertEqual(textutil.slugify("ABC"), "abc")

    def test_no_hyphen_at_either_end(self):
        self.assertEqual(textutil.slugify("--edge--"), "edge")

    def test_nothing_left_is_empty(self):
        self.assertEqual(textutil.slugify("!!!"), "")
        self.assertEqual(textutil.slugify(""), "")

    def test_a_slug_is_unchanged(self):
        self.assertEqual(textutil.slugify("already-a-slug-2"), "already-a-slug-2")


class TitleCaseStillWorks(unittest.TestCase):
    def test_title_case(self):
        self.assertEqual(textutil.title_case("hello  big world"), "Hello Big World")


if __name__ == "__main__":
    unittest.main()
