// The reports of the audio thread that reached this window. In a plugin the
// first may be from before it opened: nobody else takes them.
import { addReport, countLabel, describeReports, totalReports, type AudioErrors } from '../utils/audioErrors';

let errors = $state.raw<AudioErrors>({});

export const audioErrorStore = {
  get total(): number { return totalReports(errors); },
  get count(): string { return countLabel(errors); },
  get text(): string { return describeReports(errors); },

  receive(msg: { code?: unknown; reports?: unknown }): void {
    errors = addReport(errors, msg);
  },
};
