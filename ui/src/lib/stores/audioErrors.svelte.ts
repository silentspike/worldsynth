// The reports of the audio thread since this window opened.
import { addReport, describeReports, totalReports, type AudioErrors } from '../utils/audioErrors';

let errors = $state.raw<AudioErrors>({});

export const audioErrorStore = {
  get total(): number { return totalReports(errors); },
  get text(): string { return describeReports(errors); },

  receive(msg: { code?: unknown; reports?: unknown }): void {
    errors = addReport(errors, msg);
  },
};
