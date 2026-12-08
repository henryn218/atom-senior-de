# Step 3: Predicting GCSE results


GCSEs come five years after KS2, so any prediction from primary-school work is a long-range one. The plan is to start with something simple that can be explained and checked, then add complexity only where the data shows it makes predictions more accurate.

## Baseline: a linear mapping from SATs score to GCSE grade

The SATs scores built in this project are the natural starting point. KS2 attainment is the strongest single predictor of GCSE attainment, and it is what the DfE itself uses as the prior-attainment baseline for Progress 8. The baseline is a straight-line mapping per subject pair, `predicted_grade = a + b × scaled_score` (for example KS2 maths → GCSE maths, KS2 reading → GCSE English Language), rounded and capped to the 9–1 range. Before Atom has outcome data, `a` and `b` can be set from published national figures that link KS2 scores to GCSE grades. Once outcome data exists, they are fitted from it.

The baseline matters even if it is later replaced: every more complex model has to beat it, by a margin worth the extra complexity, to justify its place. It also inherits the uncertainty of Step 1. A Year 3 pupil's SATs score is itself a projection, so a GCSE prediction made from it is a projection of a projection, and should be shown with a wide range, not a single grade.

## Training data: historical SATs and GCSE results

A better model needs pupils whose outcomes we already know: their **actual KS2 results**, their **actual GCSE results** five years later, and the Atom activity that came before. Without that, there is nothing to fit a model to or to measure its accuracy against. Points to note:

- **Where it comes from.** Atom doesn't hold GCSE results, and most pupils leave Atom long before Year 11. Options are collecting results from parents or schools with consent, a data-sharing agreement with partner schools, or an application to the DfE's National Pupil Database (which has its own approval process and restrictions).
- **Time lag.** A pupil in Year 6 today sits GCSEs in five years, so the training set is always built from older cohorts. Changes to the KS2 tests, to GCSE grading (such as the move from A*–G to 9–1) and to grade distributions (2020–21 teacher-assessed grades) must be handled, or those cohorts left out.
- **Selection bias.** Atom families are not a random sample of pupils (many are preparing for selective-school entrance), and those who report GCSE results may differ again from those who don't. The model needs checking for how well it holds up on pupils unlike the training set.
- **Point-in-time features.** The point-in-time design in this project means training features can be rebuilt as they stood on a given date (for example, the end of Year 6), so the model is not trained on information it wouldn't have had when the prediction was made.

## Further features, and the data protection questions they raise

Several data points would probably make predictions more accurate, but each raises data protection questions, and some are special category data under UK GDPR:

| Data point | Why it might help | Data protection concern |
|---|---|---|
| Ethnicity | Attainment gaps between groups are well documented | Special category data under UK GDPR: needs an Article 9 condition, and risks a model that bakes in and repeats existing gaps |
| Gender | Known differences by subject (e.g. English) | Personal data; risk of reinforcing stereotypes in what a pupil is told they can achieve |
| Location / address | A proxy for deprivation (e.g. IMD, IDACI) and local school quality | Identifying, especially combined with other fields; postcode is a proxy for ethnicity and income |
| School type (comprehensive, grammar, independent) | Secondary school strongly shapes GCSE outcomes | Lower risk on its own, but a pupil's grammar or independent school place is itself an outcome partly driven by family wealth |
| Sibling results | Shared home environment | Data about a different person, who has not consented and may not be an Atom user |

Whether Atom can use any of these depends on the lawful basis, the consent families gave, the purpose they were told about, the fact that the data subjects are children (the ICO Children's Code applies), and whether the result is fair to every group. These are not decisions an engineer should make alone. **I would consult a data governance or data protection specialist** (likely leading to a DPIA) before collecting or using any of them, and agree in writing which fields are in scope. A model built only from attainment data (Atom work and SATs) is a reasonable first version while that is worked out.

## Choice of model

I would consult a data science or ML specialist on which models to try and how to evaluate them. For tabular data like this, these tend to work well and are good candidates:

- **Linear and ordinal regression.** An extension of the baseline with more features. Easy to explain to schools and parents, and a strong benchmark.
- **Random forests.** Pick up interactions and non-linear effects (for example, a high maths score mattering more for some subjects than others) with little tuning.
- **Gradient-boosted trees** (e.g. XGBoost, LightGBM). Usually the most accurate on tabular data, at the cost of being harder to explain.

Whatever the model, it should be judged on held-out cohorts (train on older years, test on the most recent), report a range or probability per grade rather than a single grade, and be checked for accuracy separately across groups of pupils, not just overall.

## Use existing published work where it is good enough

Government bodies already publish work linking KS2 to GCSE outcomes: the DfE's Attainment 8 estimates by KS2 prior attainment (used for Progress 8) and KS2–KS4 transition matrices, built on the full national cohort rather than Atom's subset. Before building anything, it is worth checking whether these predictions are accurate enough for Atom's purpose, by testing them against whatever outcome data Atom can gather. If they are, using them (with the source cited, like the KS2 conversion tables in `seeds/`) is cheaper, easier to defend, and avoids most of the data protection questions above. Atom's own model is only worth building if it is clearly more accurate, for example because Atom's year-on-year activity data tells us more than a single KS2 score does.
