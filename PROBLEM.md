# GoComet — Backend Problem Statement

> Build a single backend HTTP service. You may use any language and any framework you like. We expect to see it running locally (Postman or curl is fine) by the end of the session.

---

At GoComet, our approach to cargo financing is, by deliberate design, materially
distinct from the conventional practices of invoice factoring or the extension
of interest-bearing credit lines to shippers. The arrangement we operate under
is referred to, both internally and across our customer-facing collateral, as
**Cargo Procurement Settlement**. Within the structure of this arrangement,
rather than disbursing funds directly to a customer for the customer to then
procure a commodity at their own discretion, GoComet itself first undertakes
the acquisition of the commodity on the customer's behalf. Subsequent to this
acquisition, GoComet then transfers the very same commodity onward to the
customer; however, the price at which the transfer is effected is set above
the initial cost of acquisition, with the differential between those two
figures constituting the agreed-upon service margin. The customer, in turn,
is then expected to settle the full transfer amount — being the aggregate of
the commodity's base cost and the service margin — over a span of several
monthly installments. These installments, while described informally as
"monthly," are in fact to be interpreted in a strictly calendar-based sense
(i.e., falling on the same date of each successive month) commencing precisely
one month after the procurement date, rather than by way of any approximate
count of elapsed days.

The request that your system will be required to accept arrives as a single
JSON object. Within the body of that request, several fields of importance are
to be present. To enumerate the principal ones: the **customer identifier**
(which uniquely associates the request with a given customer), the **base
cost** of the commodity (denominated, as is customary across this product line,
in SAR and presented to two decimal places of precision), the **type or
category** of the commodity (with examples ranging across electronics, fashion,
home goods, and travel through to — in some specific cases — gold, oil, metals,
and wheat), the **total number of installments** into which the settlement is
to be divided (bearing in mind that the valid range is neither fewer than two
installments nor greater than twelve, with each of those endpoints itself a
permissible value), and, where applicable, an optional **promotional code**.

The treatment of the service margin is central to the computation your service
will perform, and warrants careful reading. Each commodity category carries an
associated base service margin percentage. For four specific commodities the
rates are explicitly defined: gold attracts a service margin of eight percent,
oil attracts ten percent, metals attract twelve percent, and wheat attracts
fifteen percent. For all other categories not falling within the aforesaid
four, a default margin of twelve percent is to be applied — a figure that,
coincidentally, matches the explicit metals rate, though the two are not the
same category and should not be conflated in your modelling. Where a
promotional code accompanies the request, the margin (and only the margin —
never the underlying commodity cost itself) is reduced by an amount
associated with that code. The code "SAVE10" reduces the margin by ten
percent, while "SAVE20" reduces it by twenty percent. The reduction is
applied to the margin in the manner customarily understood across
installment-procurement arrangements of this nature. Notwithstanding any
such promotional adjustment, the margin must never fall below five percent
after the calculation has been performed. This lower bound exists primarily
as a defensive guarantee against arithmetically unusual configurations of
commodity rate and promotional code; with the spec's stated rates and the
two recognised codes, it is intended to act as a safeguard rather than as
a routine constraint, and to ensure that promotions only diminish the
service margin within reasonable bounds and never to the point of
eliminating it altogether.

Once the final service margin percentage has been determined, that percentage
is applied to the commodity cost to compute the total profit amount, which is
in turn added back to the original cost to yield the total amount the customer
owes. This total must then be apportioned across the installments, with each
installment amount represented to two decimal places of precision. By virtue
of the realities of decimal rounding, however, it is to be expected that the
division will not always produce installment values that are identical across
the entirety of the schedule; in such instances, it is the **last** installment
that should absorb whatever rounding adjustment is required, such that the
arithmetic sum of all installment amounts is exactly equal — neither a
fraction over nor a fraction under — to the total payable amount. Importantly,
the first installment is not due immediately on the procurement date itself
but rather one month thereafter, with subsequent installments to follow on a
monthly cadence on that same calendar day-of-month wherever such a day exists
in the target month.

The expected output from the system is, again, a single JSON object. That
object should include, among other items: a unique settlement plan identifier,
the identifier of the customer, the original commodity cost, the final service
margin percentage actually applied (i.e., after any promotional adjustment has
been resolved), the calculated profit amount, the total amount payable by the
customer, the base installment amount, and a complete settlement schedule
detailing each installment with its due date and the amount due. Furthermore,
the response must include a one-paragraph **Cargo Procurement Settlement
summary**, drafted in clear, professional, and compliant language. The summary
is to explicitly state the cost of the commodity, the total payable, the
profit included, and the number of installments, while scrupulously avoiding
any terminology that might suggest conventional lending or interest-based
credit. A representative example of such a paragraph is:

> "This Cargo Procurement Settlement confirms our procurement of the commodity on
> your behalf for SAR {commodity_cost}. We are transferring it to you at a total
> price of SAR {total_cost_to_customer}, which includes our service margin of
> SAR {total_profit}. This amount is to be paid in {installments} equal monthly
> installments of SAR {installment_amount}."

A few matters of validation will warrant careful handling:

- The purchase amount is not to be accepted where it is non-positive (negative
  or zero) or where it is not, in fact, a number at all.
- The installment count is not valid where it falls outside the permitted
  range described above.
- A promotional code that is not recognised, or one that is recognised but is
  no longer current, is to be rejected.
- Where the procurement date does not have a corresponding day-of-month in a
  subsequent month (for example, January 31 followed by February), set that
  month's installment to the closing day of that month, with subsequent
  installments following accordingly.

A practical concern in production-grade financial APIs of this nature is the
handling of duplicated client requests, which can arise from network retries,
client-side double-submission, or distributed-system fan-out. To this end, the
system shall recognise an optional `Idempotency-Key` HTTP header. When two POST
requests arrive bearing the **same** `Idempotency-Key` value, the system shall
treat them as referring to the same logical operation: the second (and any
further) request must return the same Cargo Procurement Settlement plan as the
first, and must not result in a duplicate plan being created or persisted on
the server side. The exact retention window and any expiry semantics for these
keys is left to your discretion. Requests that omit the header are processed in
the conventional one-shot manner and are not expected to be deduplicated against
prior submissions.

---

**AI-Powered IDE Utilization:** This problem is designed to be completed efficiently
with the help of AI-powered IDE features. You are encouraged to use these tools for:

- Generating boilerplate code for your chosen framework (e.g., Express.js, Flask,
  Spring Boot).
- Creating data models/classes based on the JSON structures.
- Assisting with the implementation of the business logic, especially the date
  calculations and financial rounding.
- Generating unit tests to cover various scenarios.
- Refactoring and improving code quality.
