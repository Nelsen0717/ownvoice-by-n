"""Reuse only an exact token prefix within one polish request.

The object never survives a request or model unload. Generated tokens are
trimmed before another chunk; unsupported cache types use ordinary generation.
"""


class RequestPromptReuse:
    def __init__(self, model, tokenizer, backend=None):
        if backend is None:
            from mlx_lm import generate
            from mlx_lm.models.cache import make_prompt_cache, can_trim_prompt_cache, trim_prompt_cache
            from types import SimpleNamespace
            backend = SimpleNamespace(generate=generate, make=make_prompt_cache,
                                      can_trim=can_trim_prompt_cache, trim=trim_prompt_cache)
        self.backend = backend
        self.model, self.tokenizer = model, tokenizer
        self.cache = backend.make(model)
        self.previous = []
        self.reused_tokens = 0

    def generate(self, prompt, **kwargs):
        tokens = self.tokenizer.encode(prompt, add_special_tokens=(
            self.tokenizer.bos_token is None or not prompt.startswith(self.tokenizer.bos_token)))
        common = 0
        for a, b in zip(self.previous, tokens):
            if a != b:
                break
            common += 1
        # At least one input token must remain for generation, even on repeat.
        common = min(common, max(0, len(tokens) - 1))
        offsets = [getattr(layer, 'offset', None) for layer in self.cache]
        reusable = (common > 0 and offsets and
                    all(isinstance(n, int) and n >= common and n == offsets[0] for n in offsets)
                    and self.backend.can_trim(self.cache))
        if reusable:
            remove = offsets[0] - common
            if self.backend.trim(self.cache, remove) != remove:
                reusable = False
        if not reusable:
            self.cache = self.backend.make(self.model)
            common = 0
        self.reused_tokens += common
        self.previous = tokens
        try:
            return self.backend.generate(self.model, self.tokenizer, prompt=tokens[common:],
                            prompt_cache=self.cache, **kwargs)
        except Exception:
            self.cache = self.backend.make(self.model)
            self.previous = []
            raise
