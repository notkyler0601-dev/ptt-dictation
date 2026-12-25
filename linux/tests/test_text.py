"""Checks the text rules. Run from the linux folder:  python3 -m unittest discover tests"""

import csv
import sys
import unittest
from pathlib import Path

LINUX = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(LINUX))

from ptt_dictation import text  # noqa: E402


class Disfluency(unittest.TestCase):
    def test_same_verdicts_as_the_mac_app(self):
        """The benchmark's own list. One sentence there is a known false yes, on the
        Mac too: "that that" is good English but looks like a stutter."""
        known = "He said that that was the best option we had at the time."
        rows = [r for r in csv.reader((LINUX.parent / "bench/tools/disfluency.tsv").open(), delimiter="\t",
                                      quoting=csv.QUOTE_NONE) if r and not r[0].startswith("#")]
        self.assertGreater(len(rows), 10)
        for expected, sentence in rows:
            with self.subTest(sentence):
                self.assertEqual(text.is_disfluent(sentence), expected == "1" or sentence == known)


class Commands(unittest.TestCase):
    commands = [{"phrase": "cd downloads", "replacement": "cd ~/Downloads", "press_return": True},
                {"phrase": "empty", "replacement": ""}]

    def test_ignores_case_and_punctuation(self):
        self.assertEqual(text.match_command("CD, Downloads.", self.commands)["replacement"], "cd ~/Downloads")

    def test_only_the_whole_phrase_counts(self):
        for spoken in ("please cd downloads", "cd", "", "...", "empty"):
            self.assertIsNone(text.match_command(spoken, self.commands), spoken)


class Corrections(unittest.TestCase):
    def test_whole_words_any_case(self):
        rules = [{"heard": "cat", "corrected": "dog"}]
        self.assertEqual(text.apply_corrections("Cat catalog CAT.", rules), "dog catalog dog.")

    def test_longest_rule_first(self):
        rules = [{"heard": "cube", "corrected": "X"}, {"heard": "cube or netties", "corrected": "Kubernetes"}]
        self.assertEqual(text.apply_corrections("run cube or netties", rules), "run Kubernetes")

    def test_special_characters_stay_literal(self):
        rules = [{"heard": "path", "corrected": r"C:\new\1"}]
        self.assertEqual(text.apply_corrections("the path", rules), r"the C:\new\1")

    def test_learns_replacements_only(self):
        learn = text.extract_corrections
        self.assertEqual(learn("use cube or netties, now", "use Kubernetes, now"),
                         [{"heard": "cube or netties", "corrected": "Kubernetes"}])
        self.assertEqual(learn("deploy on vercel", "deploy on Vercel"), [{"heard": "vercel", "corrected": "Vercel"}])
        self.assertEqual(learn("a b c", "a b c d"), [])
        self.assertEqual(learn("a b c", "a c"), [])
        self.assertEqual(learn("same", "same"), [])

    def test_a_new_fix_replaces_the_old_one(self):
        merged = text.merge_corrections([{"heard": "Clod", "corrected": "Cloud"}],
                                        [{"heard": "clod", "corrected": "Claude"}, {"heard": "a", "corrected": "b"}])
        self.assertEqual(merged, [{"heard": "Clod", "corrected": "Claude"}, {"heard": "a", "corrected": "b"}])


if __name__ == "__main__":
    unittest.main()
