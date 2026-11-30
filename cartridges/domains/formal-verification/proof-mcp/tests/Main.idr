-- SPDX-License-Identifier: MPL-2.0
module Main

import ProofMcp.SafeProof

%default total

row : String -> LprObservation -> String
row label observation = label ++ "\t" ++ case lprVerdict observation of
  Just True  => "verified"
  Just False => "rejected"
  Nothing    => "null"

main : IO ()
main = traverse_ putStrLn [row "valid" CleanUnsatLine, row "altered" WitnessFailure,
                           row "malformed" InvalidInput, row "broken" CheckerFailure,
                           row "unavailable" HostFailure]
