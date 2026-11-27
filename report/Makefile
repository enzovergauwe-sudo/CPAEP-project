# Build the report PDF (run from this folder: make, or make clean)
# pdflatex runs twice so references and the TODO list resolve.
main.pdf: main.tex $(wildcard figs/*)
	pdflatex -interaction=nonstopmode -halt-on-error main.tex > /dev/null
	pdflatex -interaction=nonstopmode -halt-on-error main.tex | grep -E "Output written|Warning|Error" || true

clean:
	rm -f *.aux *.log *.out *.toc *.lot *.lof *.tdo *.fls *.fdb_latexmk *.synctex.gz

.PHONY: clean
