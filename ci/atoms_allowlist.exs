# The sites in lib/ allowed to make an atom from a string (macaw_data spec/02 §6.5), read
# by `elixir ci/atoms.exs`. Each entry is one file, a fragment of the lines it allows, how
# many lines of the file hold that fragment, the site's class and why:
#
#   (a)      a closed library vocabulary: the bound is the vocabulary's size
#   (a-host) a vocabulary host code registers: the bound is the host's registry
#   (d)      bounded by the library: the bound is stated
#
# A name a document or a client declares (b), or one derived from such names (c), is a
# string and has no entry here: the check refuses one. macaw_live makes no atom from a
# string: a supervisor's derived names are `Module.concat/2` of the host's own atom.
[]
