'use strict';
function validSequence(n) { return Number.isSafeInteger(n) && n > 0; }
function validWatermark(n) { return Number.isSafeInteger(n) && n >= 0; }
function classifySequence(sequence, retiredThrough, acceptedThrough) {
  if (!validSequence(sequence) || !validWatermark(retiredThrough) || !validWatermark(acceptedThrough) || retiredThrough > acceptedThrough) return 'invalid';
  if (sequence <= retiredThrough) return 'retired';
  if (sequence <= acceptedThrough) return 'existing';
  return sequence === acceptedThrough + 1 ? 'next' : 'gap';
}
function canRetire(sequence, retiredThrough, acceptedThrough, senderConfirmed, receiverConfirmed) {
  return validSequence(sequence) && validWatermark(retiredThrough) && validWatermark(acceptedThrough) && retiredThrough <= acceptedThrough && sequence === retiredThrough + 1 && sequence <= acceptedThrough && senderConfirmed === true && receiverConfirmed === true;
}
module.exports={validSequence,validWatermark,classifySequence,canRetire};
