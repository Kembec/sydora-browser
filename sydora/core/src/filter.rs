//! What the user typed, against the text of a tab, an archived page or a
//! chat: every word must be in it, in any order, whatever its case.

/// The words, ready to be looked for in many texts.
pub struct Filter {
    words: Vec<String>,
}

impl Filter {
    pub fn new(typed: &str) -> Self {
        let mut words: Vec<String> = typed.to_lowercase().split_whitespace().map(str::to_owned).collect();
        // The longest word rules out the most texts.
        words.sort_by_key(|word| std::cmp::Reverse(word.len()));
        Filter { words }
    }

    /// Without words everything matches.
    pub fn matches(&self, text: &str) -> bool {
        if self.words.is_empty() {
            return true;
        }
        let text = text.to_lowercase();
        self.words.iter().all(|word| text.contains(word.as_str()))
    }
}
